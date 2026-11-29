//! Veredictos de analizabilidad. Una sola fuente de verdad para el CLI y para
//! el inspector que corre en el navegador: si divergieran, la página podría
//! decir `CANDIDATE` sobre algo que el CLI rechaza.
const std = @import("std");
const types = @import("macho/types.zig");
const extras = @import("macho/extras.zig");

pub const Verdict = enum {
    INSPECTED,
    CANDIDATE,
    UNSUPPORTED_ARCH,
    UNSUPPORTED_PLATFORM,
    MISSING_DEPENDENCIES,
    ENCRYPTED_UNSUPPORTED,
    MALFORMED_ARTIFACT,

    pub fn name(self: Verdict) []const u8 {
        return @tagName(self);
    }

    /// Frase corta para UI. El veredicto nunca afirma ejecutabilidad.
    pub fn human(self: Verdict) []const u8 {
        return switch (self) {
            .INSPECTED => "analizado; no es un ejecutable iOS, no hay nada que ejecutar",
            .CANDIDATE => "sin símbolos externos: nada que resolver",
            .UNSUPPORTED_ARCH => "arquitectura distinta de arm64",
            .UNSUPPORTED_PLATFORM => "el artefacto no declara plataforma iOS",
            .MISSING_DEPENDENCIES => "importa símbolos que todavía no implementamos",
            .ENCRYPTED_UNSUPPORTED => "cifrado (cryptid != 0): fuera de alcance por diseño",
            .MALFORMED_ARTIFACT => "no se pudo interpretar como Mach-O",
        };
    }
};

pub const Inputs = struct {
    filetype: u32,
    cputype: i32,
    encryption: ?extras.Encryption,
    build_version: ?extras.BuildVersion,
    version_min: ?extras.VersionMin,
    external_imports: usize,
};

/// Orden de severidad: gana el primero que aplica. Es parte del contrato.
pub fn classify(in: Inputs) Verdict {
    if (in.encryption) |enc| {
        if (enc.cryptid != 0) return .ENCRYPTED_UNSUPPORTED;
    }
    if (in.cputype != types.CPU_TYPE_ARM64) return .UNSUPPORTED_ARCH;
    if (in.filetype != types.MH_EXECUTE) return .INSPECTED;
    if (in.build_version) |bv| {
        if (bv.platform != @intFromEnum(extras.Platform.ios)) return .UNSUPPORTED_PLATFORM;
    } else if (in.version_min) |vm| {
        if (vm.cmd != extras.LC_VERSION_MIN_IPHONEOS) return .UNSUPPORTED_PLATFORM;
    } else {
        return .UNSUPPORTED_PLATFORM;
    }
    if (in.external_imports > 0) return .MISSING_DEPENDENCIES;
    return .CANDIDATE;
}

// For the record: verdicts describe structural analyzability. They are never a
// claim that the artifact runs.
