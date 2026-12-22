//! Kleine Datentypen, die Server-Logik und native Oberfläche (Pille, Fenster) gemeinsam benutzen.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl Rect {
    pub fn width(&self) -> i32 {
        self.right - self.left
    }
    pub fn height(&self) -> i32 {
        self.bottom - self.top
    }
    pub fn contains(&self, x: i32, y: i32) -> bool {
        x >= self.left && x < self.right && y >= self.top && y < self.bottom
    }
}

/// Handlung in einem Hinweis der Pille: `label` steht neben dem Text, `id` meldet die Pille beim Klick zurück
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PillAction {
    pub id: String,
    pub label: String,
}
