//! Explicitly captured App-Shots. The image and note remain local.
use serde::{Deserialize, Serialize};
use std::{
    fs, io,
    path::{Path, PathBuf},
};
use tell_core::fsutil::{ensure_private_dir, uuid_v4, write_atomic};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Clip {
    pub id: String,
    pub window_title: String,
    pub note: String,
    pub created: f64,
}

impl Clip {
    pub fn to_markdown(&self) -> String {
        format!(
            "# App-Shot\n\n**Fenster:** {}\n\n{}\n",
            self.window_title.replace(['\r', '\n'], " "),
            self.note
        )
    }
}

#[derive(Debug, Clone)]
pub struct ClipStore {
    root: PathBuf,
}

impl ClipStore {
    pub fn new(home: &Path) -> Self {
        Self {
            root: home.join("data/clips"),
        }
    }
    fn dir(&self, id: &str) -> io::Result<PathBuf> {
        if !crate::meetings::valid_id(id) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Ungültige Clip-ID",
            ));
        }
        Ok(self.root.join(id))
    }
    pub fn create(
        &self,
        window_title: String,
        note: String,
        created: f64,
        png: &[u8],
    ) -> io::Result<Clip> {
        if !created.is_finite() || !png.starts_with(b"\x89PNG\r\n\x1a\n") {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Ungültiger Clip",
            ));
        }
        let clip = Clip {
            id: uuid_v4(),
            window_title,
            note,
            created,
        };
        let dir = self.dir(&clip.id)?;
        ensure_private_dir(&dir)?;
        // The image is durable even if metadata persistence fails.
        write_atomic(&dir.join("shot.png"), png)?;
        self.save(&clip)?;
        Ok(clip)
    }
    pub fn save(&self, clip: &Clip) -> io::Result<()> {
        let dir = self.dir(&clip.id)?;
        if !dir.join("shot.png").is_file() {
            return Err(io::Error::new(io::ErrorKind::NotFound, "Clip-Bild fehlt"));
        }
        write_atomic(&dir.join("clip.json"), &serde_json::to_vec_pretty(clip)?)
    }
    pub fn get(&self, id: &str) -> io::Result<Clip> {
        let clip: Clip = serde_json::from_slice(&fs::read(self.dir(id)?.join("clip.json"))?)?;
        if clip.id != id {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Clip-ID stimmt nicht",
            ));
        }
        Ok(clip)
    }
    pub fn image(&self, id: &str) -> io::Result<PathBuf> {
        Ok(self.dir(id)?.join("shot.png"))
    }
    pub fn delete(&self, id: &str) -> io::Result<bool> {
        let dir = self.dir(id)?;
        match fs::remove_dir_all(&dir) {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(e),
        }
    }
    pub fn list(&self) -> io::Result<Vec<Clip>> {
        let entries = match fs::read_dir(&self.root) {
            Ok(e) => e,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(vec![]),
            Err(e) => return Err(e),
        };
        let mut clips = vec![];
        for e in entries {
            let e = e?;
            if e.path().join("clip.json").is_file() {
                clips.push(self.get(&e.file_name().to_string_lossy())?);
            }
        }
        clips.sort_by(|a, b| b.created.total_cmp(&a.created));
        Ok(clips)
    }
}

pub fn encode_png(width: u32, height: u32, rgba: &[u8]) -> io::Result<Vec<u8>> {
    let mut bytes = vec![];
    {
        let mut enc = png::Encoder::new(&mut bytes, width, height);
        enc.set_color(png::ColorType::Rgba);
        enc.set_depth(png::BitDepth::Eight);
        enc.write_header()?.write_image_data(rgba)?;
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn shot_roundtrip() {
        let tmp = tempfile::tempdir().unwrap();
        let store = ClipStore::new(tmp.path());
        let png = encode_png(1, 1, &[1, 2, 3, 255]).unwrap();
        let mut clip = store
            .create("Editor".into(), "Notiz".into(), 1., &png)
            .unwrap();
        assert_eq!(fs::read(store.image(&clip.id).unwrap()).unwrap(), png);
        let mut reader = png::Decoder::new(png.as_slice()).read_info().unwrap();
        let mut pixels = vec![0; reader.output_buffer_size()];
        reader.next_frame(&mut pixels).unwrap();
        assert_eq!(pixels, [1, 2, 3, 255]);
        assert_eq!(
            clip.to_markdown(),
            "# App-Shot\n\n**Fenster:** Editor\n\nNotiz\n"
        );
        clip.note = "Neu".into();
        store.save(&clip).unwrap();
        assert_eq!(store.list().unwrap(), vec![clip]);
        assert!(store.get("../outside").is_err());
    }
}
