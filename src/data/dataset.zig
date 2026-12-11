//! fac's data, compiled in: `fac.zon` is the IR that `fac-ir` generates from
//! bootstrap/ (ROADMAP.md step 0). Importing it here turns it into constant
//! typed data at compile time, so fac reads no outside bytes at run time.

const fac = @import("fac");

pub const dataset: fac.catalog.Dataset = @import("fac.zon");
