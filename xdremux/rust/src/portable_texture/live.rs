//! People in a video can be cropped or facing away. Use the segmentation
//! classes in the current frame, independent of face detection and history.
use super::{portable_infer, PortableTexture, Raster, SelfieMasks, SIDE};

// Crops overlap by half their width. Only occupied tiles run inference.
const ZOOM: usize = 3;
const GRID: usize = 2 * ZOOM - 1;
// On the 8-bit probability maps, grow regions at 25% confidence. A ~10% hint
// covering at least 16 pixels may request a crop, which must reach 75%.
const REGION: u8 = 64;
const HINT: u8 = 24;
const MIN_HINT_PIXELS: usize = 16;
const CONFIRMED: u8 = 192;

// Walk 4-connected regions. The outermost pixels must not wrap into the next row.
fn regions(mask: &[u8], threshold: u8, mut visit: impl FnMut(&[usize])) {
    let mut active: Vec<_> = mask.iter().map(|&value| value >= threshold).collect();
    let mut pixels = Vec::new();
    for start in 0..mask.len() {
        if !active[start] {
            continue;
        }
        active[start] = false;
        pixels.clear();
        pixels.push(start);
        let mut cursor = 0;
        while cursor < pixels.len() {
            let i = pixels[cursor];
            cursor += 1;
            let mut add = |next: usize| {
                if active[next] {
                    active[next] = false;
                    pixels.push(next);
                }
            };
            if i % SIDE > 0 {
                add(i - 1);
            }
            if i % SIDE + 1 < SIDE {
                add(i + 1);
            }
            if i >= SIDE {
                add(i - SIDE);
            }
            if i + SIDE < mask.len() {
                add(i + SIDE);
            }
        }
        visit(&pixels);
    }
}

fn body(selfie: &SelfieMasks, i: usize) -> u8 {
    selfie.skin[i].saturating_add(selfie.hair[i])
}

// Foreground matting includes objects on a table. The semantic model also
// counts clothing. A few skin-colored specks must not promote a whole garment.
fn foreground(selfie: &SelfieMasks, portrait: &[u8], sky: &[u8]) -> Vec<u8> {
    let person: Vec<_> = selfie
        .person
        .iter()
        .enumerate()
        .map(|(i, &x)| x.min(portrait[i]).min(255 - sky[i]))
        .collect();
    let mut result = person.clone();
    regions(&person, REGION, |group| {
        let support = group.iter().filter(|&&i| body(selfie, i) >= 128).count();
        // Below ~3% support keep the body pixels themselves, without extending
        // their confidence to the clothing in the rest of this component.
        if support * 32 < group.len() {
            for &i in group {
                result[i] = result[i].min(body(selfie, i).max(REGION));
            }
        }
    });
    result
}

// A distant person can be omitted entirely by the foreground model. Group
// weak semantic detections by the nearest crop so nearby hints
// share one pass and small changes in their outline do not move the crop.
fn detail_crops(selfie: &SelfieMasks, portrait: &[u8], sky: &[u8]) -> [Vec<usize>; GRID * GRID] {
    let mut tiles = std::array::from_fn(|_| Vec::new());
    regions(&selfie.person, HINT, |group| {
        if group.len() < MIN_HINT_PIXELS
            || group.iter().any(|&i| portrait[i] >= REGION || sky[i] > 128)
        {
            return;
        }
        // At least one pixel must favor skin or hair over clothing. The
        // strongest response on a distant person can be the shirt.
        if group
            .iter()
            .all(|&i| body(selfie, i).saturating_mul(2) < selfie.person[i])
        {
            return;
        }
        let tile = |axis: fn(usize) -> usize| {
            let lo = group.iter().map(|&i| axis(i)).min().unwrap();
            let hi = group.iter().map(|&i| axis(i)).max().unwrap();
            (((lo + hi + 1) * ZOOM + SIDE / 2) / SIDE).clamp(1, GRID) - 1
        };
        let id = tile(|i| i % SIDE) + GRID * tile(|i| i / SIDE);
        tiles[id].extend_from_slice(group);
    });
    tiles
}

fn merge_detail(
    (col, row): (usize, usize),
    hints: &[usize],
    zoom: &SelfieMasks,
    portrait: &[u8],
    sky: &[u8],
    person: &mut [u8],
    skin: &mut [u8],
) {
    let mut seed = vec![false; SIDE * SIDE];
    for &i in hints {
        seed[i] = true;
    }
    // Combine subpixels in the original grid before applying the scene masks.
    let global = |i: usize| {
        let x = (col * (SIDE / 2) + i % SIDE) / ZOOM;
        let y = (row * (SIDE / 2) + i / SIDE) / ZOOM;
        y * SIDE + x
    };
    // Only recover subjects missed by foreground matting. A zoom can join
    // a small hint to a large object already classified in the full frame.
    regions(&zoom.person, REGION, |group| {
        if !group.iter().any(|&i| seed[global(i)])
            || !group.iter().any(|&i| zoom.person[i] >= CONFIRMED)
            || group.iter().any(|&i| portrait[global(i)] >= 128)
        {
            return;
        }
        for &i in group {
            let j = global(i);
            person[j] = person[j].max(zoom.person[i].min(255 - sky[j]));
            skin[j] = skin[j].max(zoom.skin[i]);
        }
    });
}

impl PortableTexture {
    pub(super) fn live_people(
        &self,
        image: &Raster,
        selfie: SelfieMasks,
        portrait: &[u8],
        sky: &[u8],
    ) -> Result<(Vec<u8>, Vec<u8>), String> {
        let mut person = foreground(&selfie, portrait, sky);
        let tiles = detail_crops(&selfie, portrait, sky);
        let mut skin = selfie.skin;
        let (w, h) = (image.width / ZOOM, image.height / ZOOM);
        for (id, hints) in tiles.iter().enumerate() {
            if hints.is_empty() || w == 0 || h == 0 {
                continue;
            }
            let tile = (id % GRID, id / GRID);
            let x = tile.0 * image.width / (2 * ZOOM);
            let y = tile.1 * image.height / (2 * ZOOM);
            let mut crop = Vec::with_capacity(w * h * 3);
            for row in y..y + h {
                let start = (row * image.width + x) * 3;
                crop.extend_from_slice(&image.rgb[start..start + w * 3]);
            }
            let zoom = portable_infer::run_selfie_multiclass(
                &self.session("selfie_multiclass")?,
                &crop,
                w,
                h,
            )
            .map_err(|e| format!("selfie_multiclass: {e}"))?;
            merge_detail(tile, hints, &zoom, portrait, sky, &mut person, &mut skin);
        }
        for (s, &p) in skin.iter_mut().zip(&person) {
            *s = (*s).min(p);
        }
        Ok((person, skin))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn empty() -> SelfieMasks {
        SelfieMasks {
            person: vec![0; SIDE * SIDE],
            skin: vec![0; SIDE * SIDE],
            hair: vec![0; SIDE * SIDE],
            face_skin: vec![0; SIDE * SIDE],
        }
    }

    #[test]
    fn isolated_clothes_do_not_borrow_skin_from_the_next_row() {
        let mut masks = empty();
        // Adjacent addresses at opposite edges belong to different objects.
        masks.person[SIDE - 5..SIDE + 8].fill(224);
        masks.skin[SIDE + 1] = 208;
        let mut sky = vec![0; SIDE * SIDE];
        sky[SIDE + 7] = 255;
        let person = foreground(&masks, &masks.person, &sky);
        assert!(person[SIDE - 5..SIDE].iter().all(|&v| v < 128));
        assert_eq!(&person[SIDE..SIDE + 7], &[224; 7]);
        assert_eq!(person[SIDE + 7], 0);
    }

    #[test]
    fn sparse_skin_pixels_cannot_promote_a_whole_garment() {
        let mut masks = empty();
        masks.person[..SIDE].fill(224);
        masks.skin[8] = 146;
        masks.hair[32] = 180;
        let person = foreground(&masks, &masks.person, &vec![0; SIDE * SIDE]);
        assert_eq!(person.iter().filter(|&&x| x > 128).count(), 2);
        assert_eq!((person[8], person[32]), (146, 180));
    }

    #[test]
    fn distant_hints_share_one_crop_and_foreground_needs_none() {
        let mut masks = empty();
        let start = SIDE * 13 + 23;
        for i in [start, start + 10 * SIDE] {
            masks.person[i..i + 24].fill(80);
            masks.person[i + 2] = 192;
            masks.hair[i] = 60;
        }
        let blank = vec![0; SIDE * SIDE];
        let tiles = detail_crops(&masks, &blank, &blank);
        assert_eq!(tiles[0].len(), 48);
        assert!(tiles[1..].iter().all(Vec::is_empty));
        assert!(detail_crops(&masks, &masks.person, &blank)
            .iter()
            .all(Vec::is_empty));
        masks.hair.fill(0);
        assert!(detail_crops(&masks, &blank, &blank)
            .iter()
            .all(Vec::is_empty));
    }

    #[test]
    fn zoom_requires_matching_position_and_confidence() {
        let mut masks = empty();
        let mut zoom = empty();
        let target = (SIDE / 2 + 4) * SIDE + SIDE / 2 + 6;
        let i = 12 * SIDE + 18;
        zoom.person[i..i + 6].fill(105);
        zoom.person[i + 12] = 249;
        let sky = vec![0; SIDE * SIDE];
        let mut foreground = vec![0; SIDE * SIDE];
        let mut merge = |z: &SelfieMasks, foreground: &[u8]| {
            merge_detail(
                (3, 3),
                &[target],
                z,
                foreground,
                &sky,
                &mut masks.person,
                &mut masks.skin,
            );
            (
                masks.person[target],
                masks.person[target + 1],
                masks.person[target + 4],
                masks.skin[target],
            )
        };
        assert_eq!(merge(&zoom, &foreground), (0, 0, 0, 0));
        zoom.person[i + 4] = 228;
        zoom.skin[i + 1] = 86;
        foreground[target + 1] = 224;
        assert_eq!(merge(&zoom, &foreground), (0, 0, 0, 0));
        foreground[target + 1] = 0;
        assert_eq!(merge(&zoom, &foreground), (105, 228, 0, 86));
    }
}
