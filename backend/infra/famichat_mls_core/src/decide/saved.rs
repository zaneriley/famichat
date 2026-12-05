//! The saved form of a `State`: bytes that a host keeps between steps (in
//! the browser, in IndexedDB) and gives back after a restart.
//!
//! The form has one encoding for each state, and reading it back gives the
//! same state (`from_saved(to_saved(s)) == Some(s)`). Bytes that are not the
//! form of a well-formed state give `None`: a changed or broken store never
//! gives a state that the step rules do not cover.
//!
//! Layout, all numbers big-endian: form byte 1, version u64, me u128,
//! membership u8, epoch u64, next u64, members, roster, own person (each a
//! u32 count, then u128 ids in rising order), roster fresh u8, work u8 (for
//! a pending commit: adds and removes as sets), unsent count u32, then for
//! each: id u128, posted u8, and the epoch u64 when posted.

use super::{
    ClientMessageId, DeviceId, DeviceSet, Epoch, LogPosition, Membership, PendingCommit, State,
    StateVersion, Unsent, UnsentList, View, Work,
};

const FORM: u8 = 1;

impl State {
    /// The saved form of this state.
    pub fn to_saved(&self) -> Vec<u8> {
        let v = &self.view;
        let mut out = vec![FORM];
        out.extend(self.version.get().to_be_bytes());
        out.extend(v.me.0.to_be_bytes());
        out.push(match v.membership {
            Membership::Outside => 0,
            Membership::Member => 1,
            Membership::Stopped => 2,
        });
        out.extend(v.epoch.get().to_be_bytes());
        out.extend(v.next.get().to_be_bytes());
        for set in [&v.members, &v.roster, &v.own_person] {
            put_set(&mut out, set);
        }
        out.push(u8::from(v.roster_fresh));
        match &v.work {
            Work::Idle => out.push(0),
            Work::Waiting => out.push(1),
            Work::Claiming => out.push(2),
            Work::Pending(commit) => {
                out.push(3);
                put_set(&mut out, &commit.adds);
                put_set(&mut out, &commit.removes);
            }
        }
        out.extend(count(v.unsent.len()).to_be_bytes());
        for unsent in v.unsent.iter() {
            out.extend(unsent.id.0.to_be_bytes());
            match unsent.posted_in {
                None => out.push(0),
                Some(epoch) => {
                    out.push(1);
                    out.extend(epoch.get().to_be_bytes());
                }
            }
        }
        out
    }

    /// The state of a saved form, or `None` for bytes that are not the
    /// saved form of a well-formed state.
    pub fn from_saved(bytes: &[u8]) -> Option<State> {
        let mut r = Reader(bytes);
        if r.u8()? != FORM {
            return None;
        }
        let version = StateVersion::new(r.u64()?);
        let me = DeviceId(r.u128()?);
        let membership = match r.u8()? {
            0 => Membership::Outside,
            1 => Membership::Member,
            2 => Membership::Stopped,
            _ => return None,
        };
        let epoch = Epoch::new(r.u64()?);
        let next = LogPosition::new(r.u64()?);
        let members = r.set()?;
        let roster = r.set()?;
        let own_person = r.set()?;
        let roster_fresh = match r.u8()? {
            0 => false,
            1 => true,
            _ => return None,
        };
        let work = match r.u8()? {
            0 => Work::Idle,
            1 => Work::Waiting,
            2 => Work::Claiming,
            3 => Work::Pending(PendingCommit {
                adds: r.set()?,
                removes: r.set()?,
            }),
            _ => return None,
        };
        let mut unsent = UnsentList::new();
        for _ in 0..r.u32()? {
            let id = ClientMessageId(r.u128()?);
            let posted_in = match r.u8()? {
                0 => None,
                1 => Some(Epoch::new(r.u64()?)),
                _ => return None,
            };
            unsent.push(Unsent { id, posted_in });
        }
        if !r.0.is_empty() {
            return None;
        }
        let view = View {
            me,
            membership,
            epoch,
            next,
            members,
            roster,
            own_person,
            roster_fresh,
            work,
            unsent,
        };
        view.well_formed().then_some(State { version, view })
    }
}

pub(crate) fn count(len: usize) -> u32 {
    u32::try_from(len).unwrap_or(u32::MAX)
}

pub(crate) fn put_set(out: &mut Vec<u8>, set: &DeviceSet) {
    let devices: Vec<DeviceId> = set.iter().collect();
    out.extend(count(devices.len()).to_be_bytes());
    for device in devices {
        out.extend(device.0.to_be_bytes());
    }
}

/// Reads from the front of the bytes. Each read fails at the end.
pub(crate) struct Reader<'b>(pub(crate) &'b [u8]);

impl Reader<'_> {
    fn take<const N: usize>(&mut self) -> Option<[u8; N]> {
        let (head, rest) = self.0.split_first_chunk::<N>()?;
        self.0 = rest;
        Some(*head)
    }

    pub(crate) fn u8(&mut self) -> Option<u8> {
        self.take::<1>().map(|[b]| b)
    }

    pub(crate) fn u32(&mut self) -> Option<u32> {
        self.take().map(u32::from_be_bytes)
    }

    pub(crate) fn u64(&mut self) -> Option<u64> {
        self.take().map(u64::from_be_bytes)
    }

    pub(crate) fn u128(&mut self) -> Option<u128> {
        self.take().map(u128::from_be_bytes)
    }

    /// A set: ids in strictly rising order, so each set has one form.
    pub(crate) fn set(&mut self) -> Option<DeviceSet> {
        let mut devices: Vec<DeviceId> = Vec::new();
        for _ in 0..self.u32()? {
            let device = DeviceId(self.u128()?);
            if devices.last().is_some_and(|last| *last >= device) {
                return None;
            }
            devices.push(device);
        }
        Some(devices.into_iter().collect())
    }
}
