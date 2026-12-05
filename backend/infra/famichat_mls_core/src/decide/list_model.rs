//! A model of `Vec` for the Kani proofs: a list of at most `ROOM` items
//! with no heap data. It has the functions of `Vec` that `decide` uses. A
//! push into a full list fails the proof.

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct List<T, const ROOM: usize> {
    // The first `len` items are used. The rest are `None`.
    items: [Option<T>; ROOM],
    len: usize,
}

impl<T, const ROOM: usize> List<T, ROOM> {
    pub fn new() -> Self {
        Self {
            items: [const { None }; ROOM],
            len: 0,
        }
    }

    pub fn with_capacity(_room: usize) -> Self {
        Self::new()
    }

    pub fn push(&mut self, item: T) {
        let free = self.items.get_mut(self.len);
        assert!(free.is_some(), "the model list is full");
        if let Some(slot) = free {
            *slot = Some(item);
            self.len += 1;
        }
    }

    pub fn iter(&self) -> impl Iterator<Item = &T> + Clone {
        self.items.iter().take(self.len).flatten()
    }

    pub fn iter_mut(&mut self) -> impl Iterator<Item = &mut T> {
        self.items.iter_mut().take(self.len).flatten()
    }

    pub fn first(&self) -> Option<&T> {
        self.iter().next()
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub fn retain(&mut self, keep: impl Fn(&T) -> bool) {
        let mut kept = Self::new();
        for slot in self.items.iter_mut() {
            if let Some(item) = slot.take().filter(|item| keep(item)) {
                kept.push(item);
            }
        }
        *self = kept;
    }
}
