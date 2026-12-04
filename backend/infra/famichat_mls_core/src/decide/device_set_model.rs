//! A model of `DeviceSet` for the Kani proofs: one bit for each device id
//! below 8. It has the same functions as the real set and no heap data.
//! The proofs hold for `decide` with this model in place of the real set.
//! The tests on stable Rust run the same rules with the real set.

use super::DeviceId;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DeviceSet(u8);

fn bit(device: DeviceId) -> u8 {
    match device.0 {
        0 => 1,
        1 => 2,
        2 => 4,
        3 => 8,
        4 => 16,
        5 => 32,
        6 => 64,
        7 => 128,
        _ => 0,
    }
}

impl DeviceSet {
    pub fn new() -> Self {
        Self(0)
    }

    pub fn contains(&self, device: DeviceId) -> bool {
        self.0 & bit(device) != 0
    }

    pub fn is_empty(&self) -> bool {
        self.0 == 0
    }

    pub fn iter(&self) -> impl Iterator<Item = DeviceId> + '_ {
        (0..8u128).map(DeviceId).filter(|d| self.contains(*d))
    }

    pub fn insert(&mut self, device: DeviceId) {
        self.0 |= bit(device);
    }

    pub fn is_subset(&self, other: &Self) -> bool {
        self.0 & !other.0 == 0
    }

    pub fn is_disjoint(&self, other: &Self) -> bool {
        self.0 & other.0 == 0
    }

    pub fn union(&self, other: &Self) -> Self {
        Self(self.0 | other.0)
    }

    pub fn minus(&self, other: &Self) -> Self {
        Self(self.0 & !other.0)
    }

    pub fn common(&self, other: &Self) -> Self {
        Self(self.0 & other.0)
    }

    pub(super) fn is_sorted_set(&self) -> bool {
        true
    }
}

impl FromIterator<DeviceId> for DeviceSet {
    fn from_iter<I: IntoIterator<Item = DeviceId>>(devices: I) -> Self {
        let mut set = Self::new();
        devices.into_iter().for_each(|d| set.insert(d));
        set
    }
}
