// TODO: a macro would be perfect here to reduce code repetition

/// Round to 3 decimal places. Numbers too large for that stay as they are, instead of becoming
/// infinite and saved as `null`.
fn dp3(v: f64) -> f64 {
    let rounded = (v * 1000.0).round() / 1000.0;
    if rounded.is_finite() { rounded } else { v }
}

/// (De)Serialize a [f64] rounded to 3 decimal places
pub mod f64_dp3 {
    use serde::{Deserialize, Serialize};
    use serde::{Deserializer, Serializer};

    /// Serialize a [f64] rounded to 3 decimal places
    pub fn serialize<S: Serializer>(v: &f64, s: S) -> Result<S::Ok, S::Error> {
        super::dp3(*v).serialize(s)
    }

    /// Deserialize a [f64]
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<f64, D::Error> {
        f64::deserialize(d)
    }
}

/// (De)Serialize a [`Vector2`] rounded to 3 decimal places
pub mod glam_vector2_dp3 {
    use p2d::math::Vector2;
    use serde::{Deserialize, Serialize};
    use serde::{Deserializer, Serializer};

    /// Serialize a [`Vector2`] rounded to 3 decimal places
    pub fn serialize<S: Serializer>(v: &Vector2, s: S) -> Result<S::Ok, S::Error> {
        v.map(super::dp3).serialize(s)
    }

    /// Deserialize a [`Vector2`]
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vector2, D::Error> {
        Vector2::deserialize(d)
    }
}

/// (De)Serialize a [`p2d::glamx::DAffine2`] rounded to 3 decimal places
pub mod glam_daffine2_f64_dp3 {
    use p2d::glamx::DAffine2;
    use serde::{Deserialize, Serialize};
    use serde::{Deserializer, Serializer};

    /// Serialize a [`DAffine2`] rounded to 3 decimal places
    pub fn serialize<S: Serializer>(v: &DAffine2, serializer: S) -> Result<S::Ok, S::Error> {
        let x_axis = v.x_axis.map(super::dp3);
        let y_axis = v.y_axis.map(super::dp3);
        let z_axis = v.z_axis.map(super::dp3);
        DAffine2::from_cols(x_axis, y_axis, z_axis).serialize(serializer)
    }

    /// Deserialize a [`DAffine2`]
    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<DAffine2, D::Error> {
        DAffine2::deserialize(deserializer)
    }
}

/// (De)Serialize a [Cuboid] rounded to 3 decimal places
pub mod p2d_cuboid_dp3 {
    use p2d::shape::Cuboid;
    use serde::{Deserialize, Serialize};
    use serde::{Deserializer, Serializer};

    /// Serialize a [Cuboid] rounded to 3 decimal places
    pub fn serialize<S: Serializer>(v: &Cuboid, s: S) -> Result<S::Ok, S::Error> {
        Cuboid::new(v.half_extents.map(super::dp3)).serialize(s)
    }

    /// Deserialize a [Cuboid]
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Cuboid, D::Error> {
        Cuboid::deserialize(d)
    }
}

/// (De)Serialize bytes with base64 encoding
pub mod sliceu8_base64 {
    use base64::Engine;

    use serde::{Deserializer, Serializer};

    /// Serialize bytes as base64 encoded
    pub fn serialize<S: Serializer>(v: impl AsRef<[u8]>, s: S) -> Result<S::Ok, S::Error> {
        // Written out as it is encoded, without building the whole string. Images are large.
        s.collect_str(&base64::display::Base64Display::new(
            v.as_ref(),
            &base64::engine::general_purpose::STANDARD,
        ))
    }

    /// Deserialize base64 encoded bytes
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        d.deserialize_str(Decode)
    }

    /// Decodes from where the string is, without a copy of it first. Images are large.
    struct Decode;

    impl serde::de::Visitor<'_> for Decode {
        type Value = Vec<u8>;

        fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            f.write_str("a base64 string")
        }

        fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Vec<u8>, E> {
            base64::engine::general_purpose::STANDARD
                .decode(v)
                .map_err(E::custom)
        }
    }
}
