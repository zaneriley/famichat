---------------------------------- MODULE MC ----------------------------------
(* The Victim holds a1 (trusted) and a2 (new). b1 is another person's      *)
(* device that watches. e1 is the attacker's device.                       *)
EXTENDS DeviceApproval
CONSTANTS a1, a2, b1, e1
MCReal == {a1, a2, b1}
MCEvil == {e1}
MCHeld == {a1, a2}
MCStart == {a1}
MCClients == {a1, b1}
===============================================================================
