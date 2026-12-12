import { expect, it } from "vitest";
import { resolveAppearance } from "../../js/hooks/appearance_hook";

it("keeps a reader's Plain choice above chat and shared settings", () => {
  const styles = ["meadow", "cutout", "homelab", "plain"];
  for (const shared of styles) {
    for (const local of [...styles, "", null, "unknown"]) {
      for (const plain of [true, false]) {
        let expected = shared;
        if (styles.includes(local)) expected = local;
        if (plain) expected = "plain";
        expect(resolveAppearance(shared, local, plain, styles)).toBe(expected);
      }
    }
  }
});
