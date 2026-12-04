//! A set of device ids.

use super::DeviceId;

/// A set of device ids. Kept sorted, with no id two times.
#[derive(Clone, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DeviceSet(Vec<DeviceId>);

impl DeviceSet {
    pub fn new() -> Self {
        Self(Vec::new())
    }

    pub fn contains(&self, device: DeviceId) -> bool {
        self.0.contains(&device)
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn iter(&self) -> impl Iterator<Item = DeviceId> + '_ {
        self.0.iter().copied()
    }

    pub fn insert(&mut self, device: DeviceId) {
        if !self.contains(device) {
            let at = self.0.iter().take_while(|d| **d < device).count();
            self.0.insert(at, device);
        }
    }

    pub fn is_subset(&self, other: &Self) -> bool {
        self.iter().all(|d| other.contains(d))
    }

    pub fn is_disjoint(&self, other: &Self) -> bool {
        !self.iter().any(|d| other.contains(d))
    }

    pub fn union(&self, other: &Self) -> Self {
        let mut all = self.clone();
        other.iter().for_each(|d| all.insert(d));
        all
    }

    pub fn minus(&self, other: &Self) -> Self {
        Self(self.iter().filter(|d| !other.contains(*d)).collect())
    }

    pub fn common(&self, other: &Self) -> Self {
        Self(self.iter().filter(|d| other.contains(*d)).collect())
    }

    pub(super) fn is_sorted_set(&self) -> bool {
        self.0.iter().zip(self.0.iter().skip(1)).all(|(a, b)| a < b)
    }
}

impl FromIterator<DeviceId> for DeviceSet {
    fn from_iter<I: IntoIterator<Item = DeviceId>>(devices: I) -> Self {
        let mut set = Self::new();
        devices.into_iter().for_each(|d| set.insert(d));
        set
    }
}
