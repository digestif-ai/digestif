// The enums of spec/digestif-relay.json the relay names in its own code, from the generated value
// lists (ui/src/generated), each keyed by its own values: `Kind.circle` is "circle", and a value the
// spec drops is a type error where the relay still names it.
import { bySelf } from "../../conformance/src/encoding.ts";
import { ErrorCodeValues, KindValues } from "../../ui/src/generated/ai-digestif-digestif-relay.values.ts";

/** An error code the spec names. */
export type SpecErrorCode = (typeof ErrorCodeValues)[number];

export const Code = bySelf(ErrorCodeValues);

/** The envelope kinds. */
export const Kind = bySelf(KindValues);
