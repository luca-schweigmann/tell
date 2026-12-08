//! JSON im Schreibstil von Apples `JSONSerialization`/`JSONEncoder` mit `[.prettyPrinted, .sortedKeys,
//! .withoutEscapingSlashes]`: zwei Leerzeichen Einzug, `"key" : value`, leere Container als `[\n\n  ]`, ganze Zahlen ohne
//! `.0`, kein Zeilenumbruch am Ende. Damit schreibt Tell auf Linux/Windows dieselben Bytes wie Tell auf macOS.
//! Schlüsselreihenfolge (sortiert) liefern `serde_json::Map` (BTreeMap) bzw. die Feldreihenfolge der Strukturen.

use serde::Serialize;
use serde_json::ser::Formatter;
use std::io;

#[derive(Default)]
struct SwiftFormatter {
    indent: usize,
    has_value: bool,
}

impl SwiftFormatter {
    fn newline<W: ?Sized + io::Write>(&self, w: &mut W) -> io::Result<()> {
        w.write_all(b"\n")?;
        for _ in 0..self.indent {
            w.write_all(b"  ")?;
        }
        Ok(())
    }
}

impl Formatter for SwiftFormatter {
    fn begin_array<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.indent += 1;
        self.has_value = false;
        w.write_all(b"[")
    }

    fn end_array<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.indent -= 1;
        if self.has_value {
            self.newline(w)?;
        } else {
            w.write_all(b"\n")?;
            self.newline(w)?;
        }
        w.write_all(b"]")
    }

    fn begin_array_value<W: ?Sized + io::Write>(&mut self, w: &mut W, first: bool) -> io::Result<()> {
        if !first {
            w.write_all(b",")?;
        }
        self.newline(w)
    }

    fn end_array_value<W: ?Sized + io::Write>(&mut self, _w: &mut W) -> io::Result<()> {
        self.has_value = true;
        Ok(())
    }

    fn begin_object<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.indent += 1;
        self.has_value = false;
        w.write_all(b"{")
    }

    fn end_object<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.indent -= 1;
        if self.has_value {
            self.newline(w)?;
        } else {
            w.write_all(b"\n")?;
            self.newline(w)?;
        }
        w.write_all(b"}")
    }

    fn begin_object_key<W: ?Sized + io::Write>(&mut self, w: &mut W, first: bool) -> io::Result<()> {
        if !first {
            w.write_all(b",")?;
        }
        self.newline(w)
    }

    fn begin_object_value<W: ?Sized + io::Write>(&mut self, w: &mut W) -> io::Result<()> {
        w.write_all(b" : ")
    }

    fn end_object_value<W: ?Sized + io::Write>(&mut self, _w: &mut W) -> io::Result<()> {
        self.has_value = true;
        Ok(())
    }

    fn write_f64<W: ?Sized + io::Write>(&mut self, w: &mut W, value: f64) -> io::Result<()> {
        // Swift druckt 1764460800.0 als `1764460800`; Rusts `Display` für f64 ist die kürzeste Darstellung ohne Exponent.
        write!(w, "{value}")
    }
}

/// Bytes wie `JSONSerialization`/`JSONEncoder` (siehe Moduldoku)
pub fn to_vec<T: Serialize + ?Sized>(value: &T) -> Result<Vec<u8>, serde_json::Error> {
    let mut out = Vec::new();
    let mut ser = serde_json::Serializer::with_formatter(&mut out, SwiftFormatter::default());
    value.serialize(&mut ser)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn matches_foundation_layout() {
        let v = json!({"terms": ["A"], "aliases": {}, "empty": [], "n": 3, "f": 1.5});
        let s = String::from_utf8(to_vec(&v).unwrap()).unwrap();
        assert_eq!(
            s,
            "{\n  \"aliases\" : {\n\n  },\n  \"empty\" : [\n\n  ],\n  \"f\" : 1.5,\n  \"n\" : 3,\n  \"terms\" : [\n    \"A\"\n  ]\n}"
        );
    }
}
