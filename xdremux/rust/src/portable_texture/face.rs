//! Map a rotated square FaceMesh crop into upright photo coordinates.
use super::{Raster, SIDE};
use crate::{PortableSession, YunetFace};
use serde_json::{json, Value};

type Point = [f64; 2];
// MediaPipe FaceMesh indices in Apple faceLandmarkType 1 order: both eyes
// and pupils, brows, outer/inner lips, nose, and right temple to left temple.
const VISION: [usize; 76] = [
    33, 133, 163, 153, 160, 158, 468, 263, 362, 390, 380, 387, 385, 473, 46, 52, 55, 107, 105, 70,
    276, 282, 285, 336, 334, 300, 61, 40, 37, 0, 267, 270, 409, 291, 375, 321, 405, 17, 181, 91,
    13, 14, 82, 312, 87, 317, 168, 6, 197, 195, 5, 4, 1, 19, 94, 2, 98, 327, 48, 356, 454, 323,
    361, 288, 397, 365, 379, 152, 150, 136, 172, 58, 132, 93, 234, 127,
];

pub(super) struct Face {
    pub bbox: [f64; 4],
    pub presence_logit: f64,
    pub reliable: bool,
    points: [Point; 76],
    pub(super) pose: [f64; 3],
}

struct Crop {
    center: Point,
    size: f64,
    sin: f64,
    cos: f64,
}

impl Crop {
    fn new(face: &YunetFace, image: &Raster) -> Self {
        let [x, y, w, h] = face.bbox_xywh;
        let (width, height) = (image.width as f64, image.height as f64);
        let [a, b, ..] = face.keypoints;
        let (sin, cos) = ((b[1] - a[1]) * height)
            .atan2((b[0] - a[0]) * width)
            .sin_cos();
        Self {
            center: [(x + w * 0.5) * width, (y + h * 0.5) * height],
            size: 1.5 * (w * width).max(h * height),
            sin,
            cos,
        }
    }

    fn image_point(&self, u: f64, v: f64) -> Point {
        let x = (u - 0.5) * self.size;
        let y = (v - 0.5) * self.size;
        [
            self.center[0] + x * self.cos - y * self.sin,
            self.center[1] + x * self.sin + y * self.cos,
        ]
    }

    fn tensor(&self, image: &Raster) -> Vec<f32> {
        let mut input = Vec::with_capacity(256 * 256 * 3);
        for y in 0..256 {
            for x in 0..256 {
                let [u, v] = self.image_point((x as f64 + 0.5) / 256., (y as f64 + 0.5) / 256.);
                let sx = (u - 0.5).clamp(0., (image.width - 1) as f64);
                let sy = (v - 0.5).clamp(0., (image.height - 1) as f64);
                let (x0, y0) = (sx as usize, sy as usize);
                let (x1, y1) = (
                    (x0 + 1).min(image.width - 1),
                    (y0 + 1).min(image.height - 1),
                );
                for channel in 0..3 {
                    let row = |j| {
                        let p = |i: usize| image.rgb[(j * image.width + i) * 3 + channel] as f64;
                        p(x0) + (p(x1) - p(x0)) * sx.fract()
                    };
                    input.push(((row(y0) + (row(y1) - row(y0)) * sy.fract()) / 255.) as f32);
                }
            }
        }
        input
    }
}

pub(crate) fn run_face_landmarks(
    session: &PortableSession,
    tensor: Vec<f32>,
) -> Result<(f64, Vec<f32>), String> {
    let names = session.input_names().map_err(|e| e.to_string())?;
    let input = names.first().ok_or("missing face landmark input")?;
    let out = session
        .run_f32(input, &[1, 256, 256, 3], tensor, None)
        .map_err(|e| e.to_string())?;
    let presence_logit = *out
        .iter()
        .find(|t| t.name == "Identity_1" && t.data.len() == 1)
        .and_then(|t| t.data.first())
        .filter(|x| x.is_finite())
        .ok_or("expected face presence logit (Identity_1)")? as f64;
    let values = out
        .into_iter()
        .find(|t| {
            matches!(
                t.shape.as_slice(),
                [1, 1, 1, 1434] | [1, 1434] | [1, 478, 3]
            )
        })
        .ok_or("expected 478 3D face landmarks")?
        .data;
    if values.iter().any(|c| !c.is_finite()) {
        return Err("non-finite face landmark".into());
    }
    Ok((presence_logit, values))
}

impl Face {
    pub fn infer(
        detection: &YunetFace,
        image: &Raster,
        session: &PortableSession,
    ) -> Result<Self, String> {
        let crop = Crop::new(detection, image);
        let first = Self::from_crop(detection, image, session, &crop)?;
        if first.reliable {
            return Ok(first);
        }

        // Near an image edge the aligned crop can contain a large band of
        // repeated border pixels. Retry the detector's tight upright square.
        let tight = Crop {
            size: crop.size / 1.5,
            sin: 0.,
            cos: 1.,
            center: crop.center,
        };
        Self::from_crop(detection, image, session, &tight)
    }

    fn from_crop(
        detection: &YunetFace,
        image: &Raster,
        session: &PortableSession,
        crop: &Crop,
    ) -> Result<Self, String> {
        let (presence_logit, values) = run_face_landmarks(session, crop.tensor(image))?;
        let points = VISION.map(|idx| {
            let [x, y] = crop.image_point(
                values[3 * idx] as f64 / 256.,
                values[3 * idx + 1] as f64 / 256.,
            );
            [
                (x / image.width as f64).clamp(0., 1.),
                (y / image.height as f64).clamp(0., 1.),
            ]
        });
        // Relative depth is in the same crop units as X and Y. Use the eye
        // and forehead/chin baselines instead of an assumed camera focal length.
        let delta = |a: usize, b: usize, c: usize| (values[3 * b + c] - values[3 * a + c]) as f64;
        // A partly occluded side face can produce a reversed pupil pair and
        // an inverted forehead/chin axis even with a positive presence logit.
        let [left, right, ..] = detection.keypoints;
        let eye_line = |p: Point, q: Point| {
            [
                (q[0] - p[0]) * image.width as f64,
                (q[1] - p[1]) * image.height as f64,
            ]
        };
        let [dx, dy] = eye_line(left, right);
        let [mx, my] = eye_line(points[6], points[13]);
        let reliable = presence_logit > 0.
            && dx * mx + dy * my > 0.
            && delta(33, 263, 0) > 0.
            && delta(10, 152, 1) > 0.;
        let yaw = delta(33, 263, 2).atan2(delta(33, 263, 0)).to_degrees();
        let pitch = delta(10, 152, 2).atan2(delta(10, 152, 1)).to_degrees();
        let roll = my.atan2(mx).to_degrees();
        Ok(Self {
            bbox: detection.bbox_xywh,
            presence_logit,
            reliable,
            points,
            pose: [pitch, yaw, -roll],
        })
    }

    pub fn parts(&self) -> [([f64; 4], usize); 4] {
        [
            (bounds(&self.points[46..59]), 0),
            (bounds(&self.points[26..40]), 1),
            (bounds(&self.points[14..20]), 2),
            (bounds(&self.points[20..26]), 2),
        ]
    }

    pub fn metadata(
        &self,
        id: usize,
        key: &str,
        image: &Raster,
        mask: &[u8],
        skin: &[u8],
    ) -> Option<Value> {
        if !self.reliable {
            return None;
        }
        let [_, _, w, h] = self.bbox;
        let area = |p: Point| contains(self.bbox, p);
        let mut face = Samples::default();
        let mut eyes = [Samples::default(), Samples::default()];
        let mut roi = vec![];
        let mut detail = Samples::default();
        for (i, &alpha) in mask.iter().enumerate() {
            if alpha < 16 {
                continue;
            }
            let p = super::position(i);
            roi.push(p);
            if !area(p) || skin[i] < 128 {
                continue;
            }
            let rgb = image.sample(p);
            face.add(rgb);
            // Measure local detail separately from gradients across the face.
            let [u, v] = p;
            let d = 1. / image.width as f64;
            let left = image.sample([u - d, v]);
            let right = image.sample([u + d, v]);
            detail.add(std::array::from_fn(|k| rgb[k] - 0.5 * (left[k] + right[k])));
            for (eye, j) in eyes.iter_mut().zip([6, 13]) {
                let center = self.points[j];
                if (p[0] - center[0]).abs() < w * 0.15
                    && (p[1] - center[1] - 0.09 * h).abs() < h * 0.08
                {
                    eye.add(rgb);
                }
            }
        }
        if face.n == 0 {
            return None;
        }
        let [pitch, yaw, roll] = self.pose;
        let face_color = face.color();
        let eye_color = |s: &Samples| if s.n == 0 { face_color } else { s.color() };
        let landmarks: Vec<_> = self
            .points
            .iter()
            .map(|&[x, y]| json!({"point":{"x":x,"y":y},"error":0}))
            .collect();
        let rect = |[x, y, w, h]: [f64; 4]| json!({"x":x,"y":y,"width":w,"height":h});
        Some(json!({
            "faceID":id, "faceLandmarkType":1, "faceLandmarks":landmarks,
            "facePitch":pitch, "faceYaw":yaw, "faceRoll":roll, "faceUnitOfAngle":0,
            "faceROI":rect(self.bbox), "faceSkinROI":rect(self.bbox),
            "faceROIAndLandmarksROIRelativeScalingROI":{
                "x":0, "y":0, "width":image.width, "height":image.height
            },
            "instanceMaskReferenceKey":key, "instanceROI":rect(bounds(&roi)),
            "imageStats":{
                "Mattify":{
                    "faceID":id, "AverageFaceColor":face_color,
                    "HighlightsToMaskRatio":face.highlights as f64/face.n as f64, "SkipPerson":false
                },
                "SkinSmoothingStandalone":{
                    "faceID":id, "SkinSmoothAverageFaceColour":face_color,
                    "SkinSmoothFaceRoughness":detail.variance(), "SkinSmoothSkipPerson":false
                },
                "UnderEyeBrightening":{
                    "faceID":id, "LeftEyeAverageColor":eye_color(&eyes[0]),
                    "RightEyeAverageColor":eye_color(&eyes[1]),
                    "LeftEyeLumaVariance":eyes[0].variance(), "RightEyeLumaVariance":eyes[1].variance(),
                    "LeftEyeIsBiModal":false, "RightEyeIsBiModal":false
                }
            }
        }))
    }
}

#[derive(Default)]
struct Samples {
    n: usize,
    highlights: usize,
    rgb: [f64; 3],
    luma: f64,
    squared: f64,
}
impl Samples {
    fn add(&mut self, c: [f64; 3]) {
        self.n += 1;
        for (value, channel) in self.rgb.iter_mut().zip(c) {
            *value += channel;
        }
        let y = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
        self.luma += y;
        self.squared += y * y;
        self.highlights += usize::from(y > 0.90);
    }
    fn color(&self) -> [f64; 3] {
        self.rgb.map(|v| v / self.n.max(1) as f64)
    }
    fn variance(&self) -> f64 {
        let n = self.n.max(1) as f64;
        (self.squared / n - (self.luma / n).powi(2)).max(0.)
    }
}

fn bounds(points: &[Point]) -> [f64; 4] {
    let min_x = points.iter().fold(1f64, |a, p| a.min(p[0]));
    let min_y = points.iter().fold(1f64, |a, p| a.min(p[1]));
    let max_x = points.iter().fold(0f64, |a, p| a.max(p[0]));
    let max_y = points.iter().fold(0f64, |a, p| a.max(p[1]));
    [
        min_x,
        min_y,
        (max_x - min_x).max(1. / SIDE as f64),
        (max_y - min_y).max(1. / SIDE as f64),
    ]
}
pub fn contains([x, y, w, h]: [f64; 4], [u, v]: Point) -> bool {
    (x..=x + w).contains(&u) && (y..=y + h).contains(&v)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn face_crop_is_square_in_pixels_and_tracks_the_eye_line() {
        let image = Raster {
            width: 1200,
            height: 800,
            rgb: vec![],
        };
        let detection = YunetFace {
            bbox_xywh: [0.4, 0.35, 0.2, 0.3],
            keypoints: [[0.45, 0.4], [0.55, 0.55], [0.; 2], [0.; 2], [0.; 2]],
            confidence: 1.,
        };
        let crop = Crop::new(&detection, &image);
        let [x, y] = crop.image_point(0.5, 0.5);
        assert_eq!([x, y], [600., 400.]);
        let [a, b] = crop.image_point(1., 0.5);
        let [c, d] = crop.image_point(0.5, 1.);
        assert!((a - x - (b - y)).abs() < 1e-6);
        assert!((a - x - (d - y)).abs() < 1e-6);
        assert!((a - x + (c - x)).abs() < 1e-6);
        assert!(((a - x).hypot(b - y) - 180.).abs() < 1e-6);
    }

    fn head(x: f64) -> Face {
        Face {
            bbox: [x - 0.1, 0.25, 0.2, 0.25],
            points: [[x, 0.35]; 76],
            presence_logit: 1.,
            reliable: true,
            pose: [0.; 3],
        }
    }

    #[test]
    fn occluded_face_keeps_segmentation_without_pose_or_landmark_mattes() {
        use super::super::{Mattes, SelfieMasks};
        let mut face = head(0.5);
        face.reliable = false;
        let full = vec![255; SIDE * SIDE];
        let selfie = SelfieMasks {
            skin: full.clone(),
            hair: full.clone(),
            face_skin: full.clone(),
            person: full.clone(),
        };
        let faces = [face];
        let masks = Mattes::fuse(selfie, &full, &vec![0; SIDE * SIDE], &faces);
        assert_eq!(masks.hair, full);
        assert_eq!(masks.skin, full);
        assert!(masks.parts.iter().flatten().all(|&v| v == 0));
        let raster = Raster {
            rgb: vec![255; 3],
            width: 1,
            height: 1,
        };
        assert!(faces[0]
            .metadata(1, "k", &raster, &masks.instances[0], &masks.face_skin)
            .is_none());
    }

    #[test]
    fn two_people_keep_disjoint_masks_and_independent_skin_statistics() {
        use super::super::{Mattes, SelfieMasks};
        let faces = [head(0.25), head(0.75)];
        let nx = SIDE * SIDE;
        let full = vec![255; nx];
        let mut sky = vec![0; nx];
        sky[..SIDE * 8].fill(255);
        let selfie = SelfieMasks {
            skin: full.clone(),
            face_skin: full.clone(),
            hair: vec![0; nx],
            person: full.clone(),
        };
        let masks = Mattes::fuse(selfie, &full, &sky, &faces);
        let raster = Raster {
            width: 2,
            height: 1,
            rgb: vec![255, 0, 0, 0, 0, 255],
        };
        assert!(masks.person[..SIDE * 8].iter().all(|&v| v == 0));
        for i in 0..nx {
            let (a, b) = (masks.instances[0][i], masks.instances[1][i]);
            assert!(a == 0 || b == 0);
            assert_eq!(a.max(b), masks.person[i]);
        }
        for (i, face) in faces.iter().enumerate() {
            let person = face
                .metadata(i + 1, "k", &raster, &masks.instances[i], &masks.face_skin)
                .unwrap();
            let color = &person["imageStats"]["Mattify"]["AverageFaceColor"];
            assert_eq!(color[2 * i], 1.);
            assert_eq!(color[2 - 2 * i], 0.);
            assert_eq!(person["faceLandmarks"].as_array().unwrap().len(), 76);
        }
    }
}
