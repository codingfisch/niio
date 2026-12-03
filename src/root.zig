pub const core = @import("core.zig");
pub const nifti = @import("nifti.zig");
pub const dicom = @import("dicom/dicom.zig");
pub const decompress = @import("decompress.zig");
pub const inflate = @import("inflate.zig");
pub const parallel_gunzip = @import("parallel_gunzip.zig"); // native only (threads)
pub const libdeflate = @import("vendor.zig").libdeflate; // native only

// false in -Dcodecs=core builds: no JPEG-LS / J2K
pub const full_codecs = @import("build_options").full_codecs;

pub const Volume = core.Volume;
pub const DType = core.DType;
pub const encode = @import("encode.zig"); // native only (libzstd encoder)
pub const reorient = @import("reorient.zig"); // native only (threads); lazily analysed
pub const threads = @import("threads.zig"); // native only
pub const Loaded = @import("load.zig").Loaded;
pub const load = @import("load.zig").load;
pub const loadWith = @import("load.zig").loadWith;
pub const LoadOptions = @import("load.zig").Options;
// native only; lazily analysed, so wasm never sees them
pub const Mapped = @import("load.zig").Mapped;
pub const MappedDir = @import("load.zig").MappedDir;
pub const LoadedFile = @import("load.zig").LoadedFile;

test {
    _ = @import("load.zig");
    _ = @import("encode.zig");
    _ = @import("reorient.zig");
    _ = @import("threads.zig");
    _ = @import("decompress.zig");
    _ = @import("inflate.zig");
    _ = @import("parallel_gunzip.zig");
    _ = @import("dicom/dicom.zig");
    _ = @import("fuzz.zig");
    if (full_codecs) _ = @import("dicom/jpeg2000.zig");
}
