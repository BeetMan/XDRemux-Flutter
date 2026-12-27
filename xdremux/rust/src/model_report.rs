//! Diagnostics for the local model inventory. Listing reads only models.json.
use crate::portable_models::{read_manifest, verify_role, CORE_STYLES_ROLES};
use crate::PortableRuntime;
use crate::{portable_infer, portable_texture};
use serde_json::{json, Value};

pub(crate) fn report(
    directory: &str,
    profile: Option<&str>,
    allow_research: bool,
) -> Result<Value, String> {
    let directory = crate::portable_models::models_directory(directory);
    if directory.as_os_str().is_empty() {
        return Err(
            "Set --models-dir or XDREMUX_MODELS_DIR to a folder containing models.json".into(),
        );
    }
    let dir = directory.as_path();
    let manifest = read_manifest(dir)?;
    let Some(name) = profile else {
        let mut profiles = Vec::new();
        for (name, spec) in manifest.profiles {
            let mut roles = Vec::new();
            for (role, file) in spec.named_roles() {
                roles.push(json!({
                    "role": role,
                    "kind": file.kind,
                    "path": file.path,
                    "license": file.license,
                    "researchOnly": file.is_research_only(),
                }));
            }
            profiles.push(json!({"name": name, "roles": roles}));
        }
        return Ok(json!({"success":true, "profiles":profiles}));
    };

    let spec = manifest
        .profiles
        .get(name)
        .ok_or_else(|| format!("Profile '{name}' not found in models.json"))?;
    let roles = spec.named_roles();
    if roles.is_empty() {
        return Err(format!("Profile '{name}' has no recognized model roles"));
    }
    let mut issues = Vec::new();
    let mut files = Vec::new();
    for (role, file) in roles {
        let verified = match verify_role(dir, role, file, allow_research) {
            Ok(verified) => verified,
            Err(e) => {
                issues.push(if e.starts_with(&format!("{role}:")) {
                    e
                } else {
                    format!("{role}: {e}")
                });
                continue;
            }
        };
        files.push(verified);
    }
    if !issues.is_empty() {
        return Err(issues.join("\n"));
    }

    // Profile verification includes non-Styles models. Report gaps separately
    // so a valid depth profile is not advertised as a complete Styles set.
    let missing: Vec<_> = CORE_STYLES_ROLES
        .iter()
        .filter(|role| !files.iter().any(|f| f.role == **role))
        .collect();
    let runtime = PortableRuntime::for_models(dir);
    let status = runtime.report();
    if let Some(reason) = status.reason {
        return Err(reason);
    }
    let mut loaded = Vec::new();
    let mut yunet = false;
    for file in files {
        let role = &file.role;
        let session = runtime
            .load_session(&file.absolute_path)
            .map_err(|e| format!("{role}: {e}"))?;
        if let Some(decoder) = &file.absolute_decoder_path {
            runtime
                .load_session(decoder)
                .map_err(|e| format!("{role} decoder: {e}"))?;
        }
        // Exercise the actual conversion adapters, including dynamic outputs.
        // A blank detector result must not skip the landmark model.
        let rgb = &[0; 16 * 16 * 3];
        match role.as_str() {
            "person" => portable_infer::run_modnet_portrait(&session, rgb, 16, 16).map(drop),
            "sky" => portable_infer::run_sky_segmentation(&session, rgb, 16, 16).map(drop),
            "face_detect" => {
                yunet = true;
                portable_infer::run_yunet_detection(&session, rgb, 16, 16).map(drop)
            }
            "selfie_multiclass" => {
                portable_infer::run_selfie_multiclass(&session, rgb, 16, 16).map(drop)
            }
            "face_landmarks" => {
                portable_texture::run_face_landmarks(&session, vec![0.; 256 * 256 * 3])
                    .map_err(|e| format!("{role}: {e}"))?;
                Ok(())
            }
            _ => Ok(()),
        }
        .map_err(|e| format!("{role}: {e}"))?;
        loaded.push(file.role);
    }
    Ok(json!({
        "success": true,
        "profile": name,
        "runtimeLibrary": status.dylib_path,
        "loadedRoles": loaded,
        "missingStylesRoles": missing,
        "yuNetRan": yunet,
    }))
}
