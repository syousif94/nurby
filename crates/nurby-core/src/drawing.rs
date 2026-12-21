//! DXF drawings for the drawing viewer: [`read_drawing`] reads a file with the `dxf` crate
//! (ixmilia/dxf-rs: ASCII and binary DXF) and flattens model space into lines, arcs, circles,
//! sampled paths and points in millimetres, ready to draw, snap to and measure.
//!
//! Block references are expanded (nested, arrays, mirrored and unevenly scaled ones too), a
//! dimension is drawn from its block, polyline bulges become true arcs (so their centres snap),
//! ellipses and splines are sampled. Nothing here touches the SolidCraft session: a drawing is
//! only looked at, never modelled.

use crate::{NurbyError, fail};
use dxf::entities::{Entity, EntityType};
use dxf::enums::Units;
use std::collections::{BTreeMap, HashMap};
use std::f64::consts::{PI, TAU};

/// `color` of a curve or text drawn in the view's own foreground (DXF colour 7, or none given).
pub const DEFAULT_COLOR: u32 = 0xFF00_0000;
const MAX_CURVES: usize = 2_000_000;
const MAX_DEPTH: u32 = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CurveKind {
    /// `points` = x0, y0, x1, y1.
    Line,
    /// `points` = centre x, y; `radius`; from angle `start` through `sweep` (radians, signed: + is anticlockwise).
    Arc,
    /// `points` = centre x, y; `radius`.
    Circle,
    /// `points` = x, y of each sample along a curve with no exact form here (ellipse, spline, a skewed arc).
    Path,
    /// `points` = x, y.
    Point,
}

/// What the curve was in the file; the pieces of one polyline share an `entity`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CurveSource {
    Line,
    Arc,
    Circle,
    Polyline,
    Ellipse,
    Spline,
    Solid,
    Leader,
    Point,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct DrawingCurve {
    pub kind: CurveKind,
    pub source: CurveSource,
    /// The same number for every piece of one file entity (one placement of it, inside a block).
    pub entity: u32,
    /// The entity is a closed loop (a closed polyline, a whole ellipse…).
    pub closed: bool,
    /// Index into [`Drawing::layers`].
    pub layer: u32,
    /// 0xRRGGBB, or [`DEFAULT_COLOR`].
    pub color: u32,
    pub points: Vec<f64>,
    pub radius: f64,
    pub start: f64,
    pub sweep: f64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct DrawingText {
    pub x: f64,
    pub y: f64,
    /// Letter height in mm.
    pub height: f64,
    /// Radians, anticlockwise.
    pub rotation: f64,
    pub text: String,
    pub layer: u32,
    pub color: u32,
    /// Where (x, y) is on the text: 0 left / 1 centre / 2 right, and 0 baseline / 1 middle / 2 top.
    pub h_align: u8,
    pub v_align: u8,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct DrawingLayer {
    pub name: String,
    pub color: u32,
    /// On in the file (not off or frozen).
    pub visible: bool,
    /// How many curves and texts are on it.
    pub count: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct Drawing {
    pub curves: Vec<DrawingCurve>,
    pub texts: Vec<DrawingText>,
    pub layers: Vec<DrawingLayer>,
    /// The file's unit (`$INSUNITS`) as a short name ("mm", "in", "ft"…); empty when it names none,
    /// and then its numbers are taken as they are.
    pub unit: String,
    /// Millimetres per file unit (1 when the file names none).
    pub unit_scale: f64,
    pub min_x: f64,
    pub min_y: f64,
    pub max_x: f64,
    pub max_y: f64,
    /// What was left out, for the user: "3 HATCH", "1 IMAGE"…
    pub skipped: Vec<String>,
}

/// x' = a·x + c·y + tx, y' = b·x + d·y + ty.
#[derive(Debug, Clone, Copy)]
struct Affine {
    a: f64,
    b: f64,
    c: f64,
    d: f64,
    tx: f64,
    ty: f64,
}

impl Affine {
    const IDENTITY: Affine = Affine { a: 1.0, b: 0.0, c: 0.0, d: 1.0, tx: 0.0, ty: 0.0 };
    fn scale(sx: f64, sy: f64) -> Self {
        Affine { a: sx, d: sy, ..Self::IDENTITY }
    }
    fn rotate(r: f64) -> Self {
        Affine { a: r.cos(), b: r.sin(), c: -r.sin(), d: r.cos(), tx: 0.0, ty: 0.0 }
    }
    fn translate(x: f64, y: f64) -> Self {
        Affine { tx: x, ty: y, ..Self::IDENTITY }
    }
    fn apply(&self, (x, y): (f64, f64)) -> (f64, f64) {
        (self.a * x + self.c * y + self.tx, self.b * x + self.d * y + self.ty)
    }
    /// A direction: the linear part only.
    fn turn(&self, (x, y): (f64, f64)) -> (f64, f64) {
        (self.a * x + self.c * y, self.b * x + self.d * y)
    }
    /// `self` after `inner`.
    fn after(&self, inner: &Affine) -> Affine {
        let (tx, ty) = self.apply((inner.tx, inner.ty));
        let (a, b) = self.turn((inner.a, inner.b));
        let (c, d) = self.turn((inner.c, inner.d));
        Affine { a, b, c, d, tx, ty }
    }
    fn det(&self) -> f64 {
        self.a * self.d - self.b * self.c
    }
    /// The one scale factor, when circles stay circles (rotation, even scale, mirror).
    fn similarity(&self) -> Option<f64> {
        let (l1, l2) = (self.a.hypot(self.b), self.c.hypot(self.d));
        let dot = self.a * self.c + self.b * self.d;
        let tol = 1e-9 * l1.max(l2).max(1e-300);
        ((l1 - l2).abs() <= tol.max(1e-12) && dot.abs() <= 1e-9 * l1 * l2 + 1e-300 && l1 > 0.0).then_some(l1)
    }
    fn mean_scale(&self) -> f64 {
        self.det().abs().sqrt()
    }
}

/// From an entity's own plane (its "OCS") to the drawing: a normal pointing down mirrors x.
fn ocs(normal: &dxf::Vector) -> Affine {
    if normal.z < 0.0 { Affine::scale(-1.0, 1.0) } else { Affine::IDENTITY }
}

/// AutoCAD's colour index as 0xRRGGBB.
fn aci(i: u8) -> u32 {
    let rgb = |r: f64, g: f64, b: f64| ((r.round() as u32) << 16) | ((g.round() as u32) << 8) | b.round() as u32;
    match i {
        0 | 7 => DEFAULT_COLOR,
        1 => 0xFF0000,
        2 => 0xFFFF00,
        3 => 0x00FF00,
        4 => 0x00FFFF,
        5 => 0x0000FF,
        6 => 0xFF00FF,
        8 => 0x808080,
        9 => 0xC0C0C0,
        250..=255 => {
            let v = [51.0, 91.0, 132.0, 173.0, 214.0, 255.0][(i - 250) as usize];
            rgb(v, v, v)
        }
        _ => {
            // 24 hues, 15° apart, each in five brightnesses, full and half saturated.
            let hue = f64::from((i - 10) / 10) * 15.0;
            let shade = (i - 10) % 10;
            let value = [255.0, 165.0, 127.0, 76.0, 38.0][(shade / 2) as usize];
            let h = hue / 60.0;
            let x = 1.0 - (h % 2.0 - 1.0).abs();
            let (r, g, b) = match h as u32 {
                0 => (1.0, x, 0.0),
                1 => (x, 1.0, 0.0),
                2 => (0.0, 1.0, x),
                3 => (0.0, x, 1.0),
                4 => (x, 0.0, 1.0),
                _ => (1.0, 0.0, x),
            };
            let soft = |c: f64| if shade % 2 == 1 { (c + 1.0) / 2.0 } else { c };
            rgb(soft(r) * value, soft(g) * value, soft(b) * value)
        }
    }
}

fn unit_of(u: Units) -> (&'static str, f64) {
    match u {
        Units::Inches | Units::USSurveyInch => ("in", 25.4),
        Units::Feet | Units::USSurveyFeet => ("ft", 304.8),
        Units::Yards | Units::USSurveyYard => ("yd", 914.4),
        Units::Miles | Units::USSurveyMile => ("mi", 1_609_344.0),
        Units::Millimeters => ("mm", 1.0),
        Units::Centimeters => ("cm", 10.0),
        Units::Decimeters => ("dm", 100.0),
        Units::Meters => ("m", 1000.0),
        Units::Decameters => ("dam", 1e4),
        Units::Hectometers => ("hm", 1e5),
        Units::Kilometers => ("km", 1e6),
        Units::Microinches => ("µin", 2.54e-5),
        Units::Mils => ("mil", 0.0254),
        Units::Angstroms => ("Å", 1e-7),
        Units::Nanometers => ("nm", 1e-6),
        Units::Microns => ("µm", 1e-3),
        _ => ("", 1.0),
    }
}

/// What an entity inside a block takes from the reference that placed it.
#[derive(Clone, Copy)]
struct Inherit {
    /// The reference's layer, for entities on layer "0".
    layer: Option<u32>,
    /// The reference's colour, for "by block" entities.
    color: u32,
}

#[derive(Clone, Copy)]
struct Style {
    source: CurveSource,
    entity: u32,
    closed: bool,
    layer: u32,
    color: u32,
}

struct Reader<'a> {
    blocks: HashMap<String, &'a dxf::Block>,
    layer_index: HashMap<String, u32>,
    layers: Vec<DrawingLayer>,
    curves: Vec<DrawingCurve>,
    texts: Vec<DrawingText>,
    skipped: BTreeMap<String, u32>,
    next_entity: u32,
}

impl<'a> Reader<'a> {
    fn layer(&mut self, name: &str) -> u32 {
        let key = name.to_uppercase();
        if let Some(&i) = self.layer_index.get(&key) {
            return i;
        }
        self.layers.push(DrawingLayer { name: name.to_string(), color: DEFAULT_COLOR, visible: true, count: 0 });
        let i = (self.layers.len() - 1) as u32;
        self.layer_index.insert(key, i);
        i
    }

    fn skip(&mut self, what: &str) {
        *self.skipped.entry(what.to_string()).or_default() += 1;
    }

    fn push(&mut self, kind: CurveKind, st: Style, points: Vec<f64>, radius: f64, start: f64, sweep: f64) {
        if points.iter().chain([&radius, &start, &sweep]).any(|v| !v.is_finite()) {
            return;
        }
        self.layers[st.layer as usize].count += 1;
        self.curves.push(DrawingCurve {
            kind,
            source: st.source,
            entity: st.entity,
            closed: st.closed,
            layer: st.layer,
            color: st.color,
            points,
            radius,
            start,
            sweep,
        });
    }

    fn line(&mut self, t: &Affine, st: Style, p: (f64, f64), q: (f64, f64)) {
        let (p, q) = (t.apply(p), t.apply(q));
        if (p.0 - q.0).hypot(p.1 - q.1) > 0.0 {
            self.push(CurveKind::Line, st, vec![p.0, p.1, q.0, q.1], 0.0, 0.0, 0.0);
        }
    }

    fn path(&mut self, t: &Affine, st: Style, pts: &[(f64, f64)]) {
        if pts.len() < 2 {
            return;
        }
        let flat = pts.iter().flat_map(|&p| { let q = t.apply(p); [q.0, q.1] }).collect();
        self.push(CurveKind::Path, st, flat, 0.0, 0.0, 0.0);
    }

    /// An arc about `c` from angle `start` through `sweep` (signed radians); a whole turn is a circle.
    fn arc(&mut self, t: &Affine, st: Style, c: (f64, f64), r: f64, start: f64, sweep: f64) {
        if !(r > 0.0) || sweep == 0.0 {
            return;
        }
        let whole = sweep.abs() >= TAU - 1e-9;
        if let Some(s) = t.similarity() {
            let c = t.apply(c);
            if whole {
                self.push(CurveKind::Circle, st, vec![c.0, c.1], r * s, 0.0, TAU);
            } else {
                let d = t.turn((start.cos(), start.sin()));
                self.push(CurveKind::Arc, st, vec![c.0, c.1], r * s, d.1.atan2(d.0), sweep * t.det().signum());
            }
        } else {
            // Squashed by an uneven block scale: an elliptical arc, sampled.
            let sweep = if whole { TAU } else { sweep };
            let n = ((sweep.abs() / TAU * 96.0).ceil() as usize).max(2);
            let pts: Vec<_> = (0..=n)
                .map(|i| { let a = start + sweep * i as f64 / n as f64; (c.0 + r * a.cos(), c.1 + r * a.sin()) })
                .collect();
            self.path(t, Style { closed: st.closed || whole, ..st }, &pts);
        }
    }

    /// A polyline's vertices (x, y, bulge): straight pieces as lines, bulged ones as arcs.
    fn polyline(&mut self, t: &Affine, st: Style, v: &[(f64, f64, f64)]) {
        let n = v.len();
        if n < 2 {
            return;
        }
        for i in 0..if st.closed { n } else { n - 1 } {
            let (p, q) = (v[i], v[(i + 1) % n]);
            let (dx, dy) = (q.0 - p.0, q.1 - p.1);
            let chord = dx.hypot(dy);
            if chord <= 0.0 {
                continue;
            }
            let bulge = p.2;
            if bulge.abs() < 1e-12 {
                // Two vertices closed: the straight way back would only repeat the way out.
                if n == 2 && i == 1 && v[0].2.abs() < 1e-12 {
                    continue;
                }
                self.line(t, st, (p.0, p.1), (q.0, q.1));
                continue;
            }
            // bulge = tan(sweep / 4); the centre is off the chord's middle, to its left for a + sweep.
            let sweep = 4.0 * bulge.atan();
            let off = chord / 2.0 * (1.0 - bulge * bulge) / (2.0 * bulge);
            let c = ((p.0 + q.0) / 2.0 - dy / chord * off, (p.1 + q.1) / 2.0 + dx / chord * off);
            let r = (p.0 - c.0).hypot(p.1 - c.1);
            self.arc(t, st, c, r, (p.1 - c.1).atan2(p.0 - c.0), sweep);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn text(&mut self, t: &Affine, layer: u32, color: u32, at: (f64, f64), height: f64, rotation: f64, text: String, h: u8, v: u8) {
        let text = text.trim_end().to_string();
        let at = t.apply(at);
        let dir = t.turn((rotation.cos(), rotation.sin()));
        let height = height * t.mean_scale();
        if text.is_empty() || !(height > 0.0) || !at.0.is_finite() || !at.1.is_finite() {
            return;
        }
        self.layers[layer as usize].count += 1;
        self.texts.push(DrawingText {
            x: at.0,
            y: at.1,
            height,
            rotation: dir.1.atan2(dir.0),
            text,
            layer,
            color,
            h_align: h,
            v_align: v,
        });
    }

    fn block(&mut self, name: &str, t: &Affine, inherit: Inherit, depth: u32) -> bool {
        let Some(&block) = self.blocks.get(&name.to_uppercase()) else { return false };
        let t = t.after(&Affine::translate(-block.base_point.x, -block.base_point.y));
        for e in &block.entities {
            self.entity(e, &t, inherit, depth + 1);
        }
        true
    }

    fn entity(&mut self, e: &'a Entity, t: &Affine, inherit: Inherit, depth: u32) {
        if !e.common.is_visible || self.curves.len() > MAX_CURVES {
            return;
        }
        let layer = match inherit.layer {
            Some(l) if e.common.layer == "0" => l,
            _ => self.layer(&e.common.layer),
        };
        let c = &e.common.color;
        let color = if e.common.color_24_bit != 0 {
            (e.common.color_24_bit as u32) & 0xFF_FFFF
        } else if c.is_by_block() {
            inherit.color
        } else if let Some(i) = c.index() {
            aci(i)
        } else {
            self.layers[layer as usize].color
        };
        self.next_entity += 1;
        let style = |source| Style { source, entity: self.next_entity, closed: false, layer, color };
        let xy = |p: &dxf::Point| (p.x, p.y);
        match &e.specific {
            EntityType::Line(l) => self.line(t, style(CurveSource::Line), xy(&l.p1), xy(&l.p2)),
            EntityType::Circle(c) => {
                let st = Style { closed: true, ..style(CurveSource::Circle) };
                self.arc(&t.after(&ocs(&c.normal)), st, xy(&c.center), c.radius, 0.0, TAU);
            }
            EntityType::Arc(a) => {
                let start = a.start_angle.to_radians();
                let mut sweep = (a.end_angle - a.start_angle).to_radians() % TAU;
                if sweep <= 0.0 {
                    sweep += TAU;
                }
                self.arc(&t.after(&ocs(&a.normal)), style(CurveSource::Arc), xy(&a.center), a.radius, start, sweep);
            }
            EntityType::LwPolyline(p) => {
                let v: Vec<_> = p.vertices.iter().map(|v| (v.x, v.y, v.bulge)).collect();
                let st = Style { closed: p.is_closed() && v.len() > 1, ..style(CurveSource::Polyline) };
                self.polyline(&t.after(&ocs(&p.extrusion_direction)), st, &v);
            }
            EntityType::Polyline(p) => {
                if p.is_polyface_mesh() || p.is_3d_polygon_mesh() {
                    return self.skip("POLYLINE mesh");
                }
                // A curve- or spline-fitted polyline is drawn through the vertices AutoCAD added, not its frame.
                let v: Vec<_> = p
                    .vertices()
                    .filter(|v| !v.is_spline_frame_control_point())
                    .map(|v| (v.location.x, v.location.y, if p.is_3d_polyline() { 0.0 } else { v.bulge }))
                    .collect();
                let st = Style { closed: p.is_closed() && v.len() > 1, ..style(CurveSource::Polyline) };
                let plane = if p.is_3d_polyline() { Affine::IDENTITY } else { ocs(&p.normal) };
                self.polyline(&t.after(&plane), st, &v);
            }
            EntityType::Ellipse(el) => {
                let (mx, my) = (el.major_axis.x, el.major_axis.y);
                let major = mx.hypot(my);
                if !(major > 0.0) || !(el.minor_axis_ratio > 0.0) {
                    return;
                }
                let side = if el.normal.z < 0.0 { -1.0 } else { 1.0 };
                let mut sweep = el.end_parameter - el.start_parameter;
                if sweep <= 0.0 || sweep > TAU {
                    sweep = sweep.rem_euclid(TAU);
                    if sweep == 0.0 {
                        sweep = TAU;
                    }
                }
                let whole = sweep >= TAU - 1e-9;
                if (el.minor_axis_ratio - 1.0).abs() < 1e-9 {
                    // Really a circle: keep it exact, so its centre and radius can be measured.
                    let st = Style { closed: whole, ..style(if whole { CurveSource::Circle } else { CurveSource::Arc }) };
                    let start = my.atan2(mx) + side * el.start_parameter;
                    return self.arc(t, st, xy(&el.center), major, start, side * sweep);
                }
                let (nx, ny) = (-my * el.minor_axis_ratio * side, mx * el.minor_axis_ratio * side);
                let n = ((sweep / TAU * 128.0).ceil() as usize).max(8);
                let pts: Vec<_> = (0..=n)
                    .map(|i| {
                        let a = el.start_parameter + sweep * i as f64 / n as f64;
                        (el.center.x + mx * a.cos() + nx * a.sin(), el.center.y + my * a.cos() + ny * a.sin())
                    })
                    .collect();
                self.path(t, Style { closed: whole, ..style(CurveSource::Ellipse) }, &pts);
            }
            EntityType::Spline(s) => {
                let pts = spline_points(s);
                if pts.len() < 2 {
                    return self.skip("SPLINE without points");
                }
                self.path(t, Style { closed: s.is_closed(), ..style(CurveSource::Spline) }, &pts);
            }
            EntityType::ModelPoint(p) => {
                let q = t.apply(xy(&p.location));
                self.push(CurveKind::Point, style(CurveSource::Point), vec![q.0, q.1], 0.0, 0.0, 0.0);
            }
            EntityType::Solid(s) => self.corners(t, style(CurveSource::Solid), &s.extrusion_direction, [&s.first_corner, &s.second_corner, &s.fourth_corner, &s.third_corner]),
            EntityType::Trace(s) => self.corners(t, style(CurveSource::Solid), &s.extrusion_direction, [&s.first_corner, &s.second_corner, &s.fourth_corner, &s.third_corner]),
            EntityType::Face3D(s) => self.corners(t, style(CurveSource::Solid), &dxf::Vector::z_axis(), [&s.first_corner, &s.second_corner, &s.third_corner, &s.fourth_corner]),
            EntityType::Leader(l) => {
                let v: Vec<_> = l.vertices.iter().map(|p| (p.x, p.y, 0.0)).collect();
                self.polyline(t, style(CurveSource::Leader), &v);
            }
            EntityType::Text(x) => {
                let h = match x.horizontal_text_justification as i32 { 1 | 4 => 1, 2 => 2, _ => 0 };
                let v = match x.vertical_text_justification as i32 { 2 => 1, 3 => 2, _ => 0 };
                let middle = x.horizontal_text_justification as i32 == 4;
                // Text that isn't left-aligned on its baseline is placed by its second point.
                let aligned = (h != 0 || v != 0) && (x.second_alignment_point.x != 0.0 || x.second_alignment_point.y != 0.0);
                let at = if aligned { xy(&x.second_alignment_point) } else { xy(&x.location) };
                let (h, v) = if aligned { (h, if middle { 1 } else { v }) } else { (0, 0) };
                self.text(&t.after(&ocs(&x.normal)), layer, color, at, x.text_height, x.rotation.to_radians(), plain_text(&x.value), h, v);
            }
            EntityType::MText(m) => {
                let raw = m.extended_text.concat() + &m.text;
                let rotation = if m.x_axis_direction.x != 0.0 || m.x_axis_direction.y != 0.0 {
                    m.x_axis_direction.y.atan2(m.x_axis_direction.x)
                } else {
                    m.rotation_angle.to_radians()
                };
                let a = (m.attachment_point as i32).clamp(1, 9) - 1;
                self.text(t, layer, color, xy(&m.insertion_point), m.initial_text_height, rotation, plain_text(&raw), (a % 3) as u8, (2 - a / 3) as u8);
            }
            EntityType::Attribute(a) => {
                if !a.is_invisible() {
                    self.text(&t.after(&ocs(&a.normal)), layer, color, xy(&a.location), a.text_height, a.rotation.to_radians(), plain_text(&a.value), 0, 0);
                }
            }
            // Only its placed copies (a reference's attributes) are drawn.
            EntityType::AttributeDefinition(_) => {}
            EntityType::Insert(ins) => {
                if depth >= MAX_DEPTH {
                    return self.skip("INSERT nested too deep");
                }
                let inherit = Inherit { layer: Some(layer), color };
                let place = ocs(&ins.extrusion_direction);
                let turn = Affine::rotate(ins.rotation.to_radians());
                let size = Affine::scale(ins.x_scale_factor, ins.y_scale_factor);
                let mut found = true;
                for row in 0..ins.row_count.max(1) {
                    for col in 0..ins.column_count.max(1) {
                        let step = turn.turn((f64::from(col) * ins.column_spacing, f64::from(row) * ins.row_spacing));
                        let at = Affine::translate(ins.location.x + step.0, ins.location.y + step.1);
                        let m = t.after(&place).after(&at).after(&turn).after(&size);
                        found &= self.block(&ins.name, &m, inherit, depth);
                    }
                }
                if !found {
                    self.skip("INSERT of a missing block");
                }
                for a in ins.attributes() {
                    if !a.is_invisible() {
                        self.text(&t.after(&ocs(&a.normal)), layer, color, xy(&a.location), a.text_height, a.rotation.to_radians(), plain_text(&a.value), 0, 0);
                    }
                }
            }
            EntityType::RotatedDimension(d) => self.dimension(&d.dimension_base, t, layer, color, depth),
            EntityType::RadialDimension(d) => self.dimension(&d.dimension_base, t, layer, color, depth),
            EntityType::DiameterDimension(d) => self.dimension(&d.dimension_base, t, layer, color, depth),
            EntityType::AngularThreePointDimension(d) => self.dimension(&d.dimension_base, t, layer, color, depth),
            EntityType::OrdinateDimension(d) => self.dimension(&d.dimension_base, t, layer, color, depth),
            other => {
                let name = format!("{other:?}");
                let name = name.split(['(', ' ', '{']).next().unwrap_or("entity").to_uppercase();
                self.skip(&name);
            }
        }
    }

    /// The outline of a SOLID / TRACE / 3DFACE, corners in drawing order.
    fn corners(&mut self, t: &Affine, st: Style, normal: &dxf::Vector, c: [&dxf::Point; 4]) {
        let mut v: Vec<(f64, f64, f64)> = c.iter().map(|p| (p.x, p.y, 0.0)).collect();
        v.dedup();
        if v.len() > 1 && v.first() == v.last() {
            v.pop();
        }
        self.polyline(&t.after(&ocs(normal)), Style { closed: v.len() > 2, ..st }, &v);
    }

    /// A dimension is drawn by the block the file keeps for it (its lines, arrows and text).
    fn dimension(&mut self, d: &dxf::entities::DimensionBase, t: &Affine, layer: u32, color: u32, depth: u32) {
        if d.block_name.is_empty() || !self.block(&d.block_name, t, Inherit { layer: Some(layer), color }, depth) {
            self.skip("DIMENSION without its block");
        }
    }
}

/// A spline's curve as points: its NURBS evaluated, or failing that its fit points joined.
fn spline_points(s: &dxf::entities::Spline) -> Vec<(f64, f64)> {
    let p = s.degree_of_curve.max(1) as usize;
    let n = s.control_points.len();
    let k = &s.knot_values;
    if n > p && k.len() == n + p + 1 && k[n] > k[p] {
        let w = |i: usize| s.weight_values.get(i).copied().filter(|w| *w > 0.0).unwrap_or(1.0);
        let samples = (n * 12).clamp(24, 4000);
        return (0..=samples)
            .map(|i| {
                let u = k[p] + (k[n] - k[p]) * i as f64 / samples as f64;
                // The knot span holding u.
                let mut span = p;
                while span < n - 1 && u >= k[span + 1] {
                    span += 1;
                }
                let mut d: Vec<[f64; 3]> = (0..=p)
                    .map(|j| { let c = &s.control_points[j + span - p]; let w = w(j + span - p); [c.x * w, c.y * w, w] })
                    .collect();
                for r in 1..=p {
                    for j in (r..=p).rev() {
                        let i = j + span - p;
                        let den = k[i + p - r + 1] - k[i];
                        let a = if den.abs() < 1e-300 { 0.0 } else { (u - k[i]) / den };
                        for m in 0..3 {
                            d[j][m] = (1.0 - a) * d[j - 1][m] + a * d[j][m];
                        }
                    }
                }
                (d[p][0] / d[p][2], d[p][1] / d[p][2])
            })
            .collect();
    }
    let source = if s.fit_points.len() >= 2 { &s.fit_points } else { &s.control_points };
    source.iter().map(|p| (p.x, p.y)).collect()
}

/// Text as it reads: MTEXT's formatting codes and the `%%` symbols taken out.
fn plain_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut it = raw.chars().peekable();
    while let Some(c) = it.next() {
        match c {
            '\\' => match it.next() {
                Some('P') | Some('X') => out.push('\n'),
                Some('~') => out.push(' '),
                Some(c @ ('\\' | '{' | '}')) => out.push(c),
                // Switches with no value: underline, overline, strike-through.
                Some('L' | 'l' | 'O' | 'o' | 'K' | 'k') => {}
                // Stacked text "\Sabove^below;".
                Some('S') => {
                    for c in it.by_ref() {
                        match c {
                            ';' => break,
                            '^' | '#' => out.push('/'),
                            c => out.push(c),
                        }
                    }
                }
                Some('U') if it.peek() == Some(&'+') => {
                    it.next();
                    let hex: String = (0..4).filter_map(|_| it.next()).collect();
                    out.extend(u32::from_str_radix(&hex, 16).ok().and_then(char::from_u32));
                }
                // Everything else carries a value up to ";" (font, height, colour, alignment…).
                Some(c) if c.is_ascii_alphabetic() => {
                    for c in it.by_ref() {
                        if c == ';' {
                            break;
                        }
                    }
                }
                Some(c) => out.push(c),
                None => {}
            },
            '{' | '}' => {}
            '%' if it.peek() == Some(&'%') => {
                it.next();
                match it.next() {
                    Some('c' | 'C') => out.push('⌀'),
                    Some('d' | 'D') => out.push('°'),
                    Some('p' | 'P') => out.push('±'),
                    Some('%') => out.push('%'),
                    // %%u / %%o switch under- and overlining.
                    Some('u' | 'U' | 'o' | 'O' | 'k' | 'K') | None => {}
                    Some(c) => out.push(c),
                }
            }
            c => out.push(c),
        }
    }
    out
}

/// A DWG file as the DXF reader's drawing: acadrust decodes it (R13 to 2018 and later) and writes it
/// out as binary DXF in memory, so both formats go through the one flattening below.
fn load_dwg(path: &str, name: &str) -> Result<dxf::Drawing, NurbyError> {
    let read = |options: acadrust::DwgReadOptions| {
        acadrust::DwgReader::from_file_with_options(path, options.without_roundtrip_data()).and_then(|mut r| r.read())
    };
    // A file that doesn't read cleanly is read again leniently, for whatever of it can be shown.
    let mut doc = match read(acadrust::DwgReadOptions::default()) {
        Ok(doc) => doc,
        Err(e) => match read(acadrust::DwgReadOptions::failsafe()) {
            Ok(doc) if doc.entities().next().is_some() => doc,
            _ => return Err(fail(format!("Couldn't read {name}: {e}"))),
        },
    };
    // Objects it couldn't decode (constraint groups…) can't be written as DXF, and nothing drawn needs them.
    doc.objects.retain(|_, o| !matches!(o, acadrust::objects::ObjectType::Unknown { .. }));
    let bytes = acadrust::DxfWriter::new_binary(&doc)
        .write_to_vec()
        .map_err(|e| fail(format!("Couldn't read {name}: {e}")))?;
    drop(doc);
    dxf::Drawing::load(&mut std::io::Cursor::new(bytes)).map_err(|e| fail(format!("Couldn't read {name}: {e}")))
}

/// Read a DXF (ASCII or binary) or DWG file as a flat drawing of its model space, in millimetres.
#[uniffi::export]
pub fn read_drawing(path: String) -> Result<Drawing, NurbyError> {
    let name = std::path::Path::new(&path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let head = {
        use std::io::Read;
        let mut buf = [0u8; 6];
        let mut f = std::fs::File::open(&path).map_err(|e| fail(format!("Couldn't open {name}: {e}")))?;
        let n = f.read(&mut buf).unwrap_or(0);
        buf[..n].to_vec()
    };
    // A DWG starts with its version ("AC1032"), whatever the file is called.
    let file = if head.starts_with(b"AC10") || head.starts_with(b"AC1.") || head.starts_with(b"AC2.") || head.starts_with(b"MC0.") {
        load_dwg(&path, &name)?
    } else {
        dxf::Drawing::load_file(&path).map_err(|e| fail(format!("Couldn't read {name}: {e}")))?
    };

    let (unit, unit_scale) = unit_of(file.header.default_drawing_units);
    let mut r = Reader {
        blocks: file.blocks().map(|b| (b.name.to_uppercase(), b)).collect(),
        layer_index: HashMap::new(),
        layers: Vec::new(),
        curves: Vec::new(),
        texts: Vec::new(),
        skipped: BTreeMap::new(),
        next_entity: 0,
    };
    for l in file.layers() {
        let i = r.layer(&l.name) as usize;
        r.layers[i].color = l.color.index().map(aci).unwrap_or(DEFAULT_COLOR);
        r.layers[i].visible = l.is_layer_on && !l.color.is_turned_off();
    }
    let root = Affine::scale(unit_scale, unit_scale);
    let top = Inherit { layer: None, color: DEFAULT_COLOR };
    for e in file.entities() {
        if !e.common.is_in_paper_space {
            r.entity(e, &root, top, 0);
        }
    }
    if r.curves.len() > MAX_CURVES {
        return Err(fail(format!("{name} is too large to show here (over {MAX_CURVES} curves).")));
    }

    let (mut lo, mut hi) = ((f64::INFINITY, f64::INFINITY), (f64::NEG_INFINITY, f64::NEG_INFINITY));
    let mut grow = |x: f64, y: f64| {
        lo = (lo.0.min(x), lo.1.min(y));
        hi = (hi.0.max(x), hi.1.max(y));
    };
    for c in &r.curves {
        match c.kind {
            CurveKind::Circle => {
                grow(c.points[0] - c.radius, c.points[1] - c.radius);
                grow(c.points[0] + c.radius, c.points[1] + c.radius);
            }
            CurveKind::Arc => {
                // Its ends, and each axis direction it passes through.
                let at = |a: f64| (c.points[0] + c.radius * a.cos(), c.points[1] + c.radius * a.sin());
                for a in [c.start, c.start + c.sweep] {
                    let p = at(a);
                    grow(p.0, p.1);
                }
                let (from, to) = if c.sweep >= 0.0 { (c.start, c.start + c.sweep) } else { (c.start + c.sweep, c.start) };
                let mut q = (from / (PI / 2.0)).ceil();
                while q * PI / 2.0 <= to {
                    let p = at(q * PI / 2.0);
                    grow(p.0, p.1);
                    q += 1.0;
                }
            }
            _ => c.points.chunks_exact(2).for_each(|p| grow(p[0], p[1])),
        }
    }
    for t in &r.texts {
        grow(t.x, t.y);
    }
    if !lo.0.is_finite() {
        (lo, hi) = ((0.0, 0.0), (0.0, 0.0));
    }
    Ok(Drawing {
        curves: r.curves,
        texts: r.texts,
        layers: r.layers,
        unit: unit.to_string(),
        unit_scale,
        min_x: lo.0,
        min_y: lo.1,
        max_x: hi.0,
        max_y: hi.1,
        skipped: r.skipped.into_iter().map(|(what, n)| format!("{n} {what}")).collect(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(name: &str, body: &str) -> String {
        let path = std::env::temp_dir().join(format!("nurby-dxf-{}-{name}.dxf", std::process::id()));
        std::fs::write(&path, body).unwrap();
        path.to_string_lossy().into_owned()
    }

    /// Group codes and values, one per line, from "code value" pairs separated by '|'.
    fn dxf(pairs: &str) -> String {
        pairs.split('|').map(|p| { let (c, v) = p.trim().split_once(' ').unwrap(); format!("{c}\n{v}\n") }).collect()
    }

    #[test]
    fn lines_arcs_and_units() {
        let path = write("basic", &dxf("0 SECTION|2 HEADER|9 $INSUNITS|70 1|0 ENDSEC|0 SECTION|2 ENTITIES|\
            0 LINE|8 Cuts|10 0|20 0|11 2|21 0|\
            0 CIRCLE|8 Cuts|62 1|10 1|20 1|40 0.5|\
            0 ARC|8 0|10 0|20 0|40 1|50 0|51 90|\
            0 ENDSEC|0 EOF"));
        let d = read_drawing(path).unwrap();
        assert_eq!((d.unit.as_str(), d.unit_scale), ("in", 25.4));
        assert_eq!(d.curves.len(), 3);
        assert_eq!(d.curves[0].points, vec![0.0, 0.0, 50.8, 0.0]);
        assert_eq!((d.curves[1].kind, d.curves[1].color), (CurveKind::Circle, 0xFF0000));
        assert!((d.curves[1].radius - 12.7).abs() < 1e-9);
        let arc = &d.curves[2];
        assert_eq!(arc.kind, CurveKind::Arc);
        assert!((arc.sweep - PI / 2.0).abs() < 1e-9 && arc.start.abs() < 1e-9);
        assert_eq!(d.layers.iter().map(|l| l.name.as_str()).collect::<Vec<_>>(), ["Cuts", "0"]);
        assert!((d.max_y - 38.1).abs() < 1e-9 && d.min_x.abs() < 1e-9);
    }

    #[test]
    fn polyline_bulge_is_an_arc() {
        // A closed "D": a straight side and a half circle back, bulge 1.
        let path = write("bulge", &dxf("0 SECTION|2 ENTITIES|0 LWPOLYLINE|8 0|90 2|70 1|10 0|20 0|42 1|10 0|20 10|0 ENDSEC|0 EOF"));
        let d = read_drawing(path).unwrap();
        assert_eq!(d.unit, "");
        assert_eq!(d.curves.len(), 2);
        let arc = &d.curves[0];
        assert_eq!((arc.kind, arc.closed), (CurveKind::Arc, true));
        assert!((arc.points[0]).abs() < 1e-9 && (arc.points[1] - 5.0).abs() < 1e-9 && (arc.radius - 5.0).abs() < 1e-9);
        assert!((arc.sweep - PI).abs() < 1e-9);
        assert_eq!(d.curves[1].kind, CurveKind::Line);
        assert_eq!(d.curves[0].entity, d.curves[1].entity);
        // The half circle bulges out to x = 5.
        assert!((d.max_x - 5.0).abs() < 1e-9);
    }

    #[test]
    fn blocks_are_expanded() {
        let path = write("insert", &dxf("0 SECTION|2 BLOCKS|0 BLOCK|8 0|2 HOLE|70 0|10 0|20 0|30 0|3 HOLE|\
            0 CIRCLE|8 0|62 0|10 1|20 0|40 1|0 LINE|8 0|10 0|20 0|11 1|21 0|0 ENDBLK|0 ENDSEC|\
            0 SECTION|2 ENTITIES|0 INSERT|8 Holes|62 3|2 HOLE|10 10|20 10|41 2|42 2|50 90|\
            0 INSERT|8 Holes|2 HOLE|10 0|20 0|41 2|42 1|0 ENDSEC|0 EOF"));
        let d = read_drawing(path).unwrap();
        let holes = d.layers.iter().position(|l| l.name == "Holes").unwrap() as u32;
        // Turned 90° and doubled: the circle at (1, 0) lands at (10, 12) with radius 2, on the reference's
        // layer and in its colour.
        let c = &d.curves[0];
        assert_eq!((c.kind, c.layer, c.color), (CurveKind::Circle, holes, 0x00FF00));
        assert!((c.points[0] - 10.0).abs() < 1e-9 && (c.points[1] - 12.0).abs() < 1e-9 && (c.radius - 2.0).abs() < 1e-9);
        assert_eq!(d.curves[1].points.iter().map(|v| v.round()).collect::<Vec<_>>(), [10.0, 10.0, 10.0, 12.0]);
        // Scaled unevenly, the circle is an ellipse: a closed sampled path.
        assert_eq!((d.curves[2].kind, d.curves[2].closed), (CurveKind::Path, true));
        assert_eq!(d.curves.len(), 4);
    }

    #[test]
    fn text_codes() {
        assert_eq!(plain_text(r"{\fArial|b0;\H2.5;%%c12} \S1^2;\PNext"), "⌀12 1/2\nNext");
        assert_eq!(plain_text("45%%d %%p0.1"), "45° ±0.1");
    }

    #[test]
    fn dwg_is_read() {
        use acadrust::entities::{Circle, EntityType, Line};
        let mut doc = acadrust::CadDocument::new();
        doc.add_entity(EntityType::Line(Line::from_coords(0.0, 0.0, 0.0, 30.0, 40.0, 0.0))).unwrap();
        doc.add_entity(EntityType::Circle(Circle::from_coords(5.0, 5.0, 0.0, 2.5))).unwrap();
        // Named .dxf on purpose: the file's first bytes say what it is, not its name.
        let path = write("dwg", "");
        acadrust::DwgWriter::write_to_file(&path, &doc).unwrap();
        let d = read_drawing(path).unwrap();
        assert_eq!(d.curves.len(), 2);
        assert_eq!((d.curves[0].kind, &d.curves[0].points), (CurveKind::Line, &vec![0.0, 0.0, 30.0, 40.0]));
        assert_eq!((d.curves[1].kind, d.curves[1].radius), (CurveKind::Circle, 2.5));
    }

    #[test]
    fn broken_dwg_is_an_error() {
        let path = write("notdwg", "AC1032 not really");
        assert!(read_drawing(path).is_err());
    }

    /// `NURBY_DWG_DIR=<folder> cargo test -p nurby-core dwg_folder -- --ignored --nocapture` reads every
    /// .dwg under a folder and prints what came out of each.
    #[test]
    #[ignore]
    fn dwg_folder() {
        fn walk(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
            for e in std::fs::read_dir(dir).into_iter().flatten().flatten() {
                let p = e.path();
                if p.is_dir() { walk(&p, out) } else if p.extension().is_some_and(|x| x.eq_ignore_ascii_case("dwg")) { out.push(p) }
            }
        }
        let mut files = Vec::new();
        walk(std::path::Path::new(&std::env::var("NURBY_DWG_DIR").unwrap()), &mut files);
        files.sort();
        for f in files {
            let name = f.file_name().unwrap().to_string_lossy().into_owned();
            match read_drawing(f.to_string_lossy().into_owned()) {
                Ok(d) => println!("{name}: {} curves, {} texts, {} layers, unit {:?}, {:.1} x {:.1} mm, skipped {:?}",
                    d.curves.len(), d.texts.len(), d.layers.len(), d.unit, d.max_x - d.min_x, d.max_y - d.min_y, d.skipped),
                Err(e) => println!("{name}: ERROR {e}"),
            }
        }
    }
}
