//! What a client remembers about a navigation that did not simply
//! load: the helper's certificate verdict (`ev_cert_error`) and the last
//! main-frame failure (`ev_load_error`). Shared by the headless driver
//! (`ipc/webdrive.zig`) and the GUI face (`ui/webface.zig`) so both
//! report the same shape over `web-list` and the MCP tools, and so the
//! rule for when a record stops describing the view lives ONCE.
//!
//! Std-only; in both test roots.

const std = @import("std");
const repeat = @import("../util/repeat.zig").repeat;
const proto = @import("protocol.zig");
const urlhost = @import("urlhost.zig");

pub const CertVerdict = enum {
    /// The helper is holding the request and a person has not answered
    /// yet (GUI interstitial). A headless client never reports this: it
    /// answers the hold itself.
    pending,
    accepted,
    refused,

    pub fn name(self: CertVerdict) []const u8 {
        return @tagName(self);
    }
};

/// One `ev_cert_error`, owned strings.
pub const CertRec = struct {
    verdict: CertVerdict,
    code: i32,
    url: []u8,
    host: []u8,
    msg: []u8,
    subject: []u8,
    issuer: []u8,
    fingerprint: []u8,

    pub fn init(gpa: std.mem.Allocator, ev: proto.EvCertError, verdict: CertVerdict) !CertRec {
        const url = try gpa.dupe(u8, ev.url);
        errdefer gpa.free(url);
        const host = try gpa.dupe(u8, ev.host);
        errdefer gpa.free(host);
        const msg = try gpa.dupe(u8, ev.msg);
        errdefer gpa.free(msg);
        const subject = try gpa.dupe(u8, ev.subject);
        errdefer gpa.free(subject);
        const issuer = try gpa.dupe(u8, ev.issuer);
        errdefer gpa.free(issuer);
        const fingerprint = try gpa.dupe(u8, ev.fingerprint);
        errdefer gpa.free(fingerprint);
        return .{
            .verdict = verdict,
            .code = ev.code,
            .url = url,
            .host = host,
            .msg = msg,
            .subject = subject,
            .issuer = issuer,
            .fingerprint = fingerprint,
        };
    }

    pub fn free(self: *CertRec, gpa: std.mem.Allocator) void {
        gpa.free(self.url);
        gpa.free(self.host);
        gpa.free(self.msg);
        gpa.free(self.subject);
        gpa.free(self.issuer);
        gpa.free(self.fingerprint);
    }

    /// The JSON shape; slices borrow the record.
    pub fn wire(self: *const CertRec) CertWire {
        return .{
            .state = self.verdict.name(),
            .code = self.code,
            .url = self.url,
            .host = self.host,
            .msg = self.msg,
            .subject = self.subject,
            .issuer = self.issuer,
            .fingerprint = self.fingerprint,
        };
    }
};

/// One `ev_load_error`, owned strings. The same shape records an
/// `ev_load_retry` (`initRetry`): the failure the helper healed on its
/// own, kept until the client's NEXT navigation request rather than
/// the next started load, because the retry's own start would erase it
/// before anyone could read it (`navigationRequested`).
pub const LoadErrRec = struct {
    code: i32,
    url: []u8,
    msg: []u8,

    pub fn init(gpa: std.mem.Allocator, ev: proto.EvLoadError) !LoadErrRec {
        return initParts(gpa, ev.code, ev.url, ev.msg);
    }

    pub fn initRetry(gpa: std.mem.Allocator, ev: proto.EvLoadRetry) !LoadErrRec {
        return initParts(gpa, ev.code, ev.url, ev.msg);
    }

    fn initParts(gpa: std.mem.Allocator, code: i32, url_text: []const u8, msg_text: []const u8) !LoadErrRec {
        const url = try gpa.dupe(u8, url_text);
        errdefer gpa.free(url);
        const msg = try gpa.dupe(u8, msg_text);
        errdefer gpa.free(msg);
        return .{ .code = code, .url = url, .msg = msg };
    }

    pub fn free(self: *LoadErrRec, gpa: std.mem.Allocator) void {
        gpa.free(self.url);
        gpa.free(self.msg);
    }

    pub fn wire(self: *const LoadErrRec) LoadErrWire {
        return .{ .code = self.code, .url = self.url, .msg = self.msg };
    }
};

/// The certificate verdict as it travels in `web-list` JSON and in the
/// MCP tool results; the same field names on both backends. `state` is
/// a `CertVerdict` name.
pub const CertWire = struct {
    state: []const u8 = "",
    code: i32 = 0,
    url: []const u8 = "",
    host: []const u8 = "",
    msg: []const u8 = "",
    subject: []const u8 = "",
    issuer: []const u8 = "",
    fingerprint: []const u8 = "",
};

pub const LoadErrWire = struct {
    code: i32 = 0,
    url: []const u8 = "",
    msg: []const u8 = "",
};

/// A new document is on its way: the previous failure no longer
/// describes the view, and a pending or refused certificate belonged to
/// the navigation that is being replaced. An ACCEPTED one is kept while
/// the new load is on the same host, because the page that arrives will
/// stand on it. `url` may be EMPTY: the helper's load-start event
/// carries the view's url as it knew it, which for a freshly created
/// view is nothing yet (the address-change callback fills it later),
/// and an unknown host must not read as a different one.
pub fn loadStarted(gpa: std.mem.Allocator, cert: *?CertRec, load_error: *?LoadErrRec, url: []const u8) void {
    dropFailure(gpa, load_error);
    if (cert.*) |*rec| {
        const host = urlhost.hostOf(url, urlhost.site);
        const keep = rec.verdict == .accepted and
            (host.len == 0 or std.ascii.eqlIgnoreCase(host, rec.host));
        if (!keep) {
            rec.free(gpa);
            cert.* = null;
        }
    }
}

/// The client asked for a navigation (navigate, reload, back, forward):
/// how the previous one ended no longer describes what the client is
/// waiting on. `loadStarted` would drop the failure too, but a slow page
/// starts long after it was asked for, and a refused one never does; until
/// then the old failure read as the new navigation's. An ACCEPTED
/// certificate stays: the page it is about stands until another commits.
///
/// Only this clears a retry; a started load does not, since the retried
/// load's own start is the first thing to follow the record. A client that
/// keeps none passes null.
pub fn navigationRequested(gpa: std.mem.Allocator, cert: *?CertRec, load_error: *?LoadErrRec, retry: ?*?LoadErrRec) void {
    dropFailure(gpa, load_error);
    if (retry) |r| dropFailure(gpa, r);
    if (cert.*) |*rec| if (rec.verdict != .accepted) {
        rec.free(gpa);
        cert.* = null;
    };
}

fn dropFailure(gpa: std.mem.Allocator, record: *?LoadErrRec) void {
    if (record.*) |*old| old.free(gpa);
    record.* = null;
}

/// Whether a navigation action asks the engine for a document. Back and
/// forward with nowhere to go, and stop, leave the view as it is.
pub fn actionNavigates(action: proto.NavAct, can_back: bool, can_fwd: bool) bool {
    return switch (action) {
        .back => can_back,
        .forward => can_fwd,
        .reload, .reload_no_cache => true,
        .stop, _ => false,
    };
}

/// A SHA-256 fingerprint as the helper reports it: 64 hex digits, any
/// case. Anything else cannot match a certificate and is refused at the
/// call rather than silently never matching.
pub fn validFingerprint(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

test "validFingerprint accepts 64 hex digits of any case and nothing else" {
    try std.testing.expect(validFingerprint(repeat("ab", 32)));
    try std.testing.expect(validFingerprint(repeat("AB", 32)));
    try std.testing.expect(!validFingerprint(repeat("ab", 31)));
    try std.testing.expect(!validFingerprint(repeat("zz", 32)));
    try std.testing.expect(!validFingerprint(""));
}

test "loadStarted drops failures and non-accepted verdicts, keeps an accepted one on its host" {
    const gpa = std.testing.allocator;
    const ev = proto.EvCertError{
        .view = 1,
        .code = -202,
        .url = "https://10.0.0.1/",
        .host = "10.0.0.1",
        .msg = "CERT_AUTHORITY_INVALID",
        .subject = "CN=x",
        .issuer = "CN=x",
        .fingerprint = repeat("ab", 32),
    };
    var cert: ?CertRec = try CertRec.init(gpa, ev, .refused);
    var load_error: ?LoadErrRec = try LoadErrRec.init(gpa, .{ .view = 1, .code = -202, .url = "https://10.0.0.1/", .msg = "ERR" });
    loadStarted(gpa, &cert, &load_error, "https://10.0.0.1/login");
    try std.testing.expect(cert == null);
    try std.testing.expect(load_error == null);

    cert = try CertRec.init(gpa, ev, .accepted);
    loadStarted(gpa, &cert, &load_error, "HTTPS://10.0.0.1/login");
    try std.testing.expect(cert != null);
    try std.testing.expectEqualStrings("accepted", cert.?.wire().state);
    // A load-start with no url yet (fresh view) keeps it.
    loadStarted(gpa, &cert, &load_error, "");
    try std.testing.expect(cert != null);
    loadStarted(gpa, &cert, &load_error, "https://other.test/");
    try std.testing.expect(cert == null);

    cert = try CertRec.init(gpa, ev, .pending);
    loadStarted(gpa, &cert, &load_error, "https://10.0.0.1/");
    try std.testing.expect(cert == null);
}

test "a retry record survives started loads and clears on the next navigation request" {
    const gpa = std.testing.allocator;
    var retry: ?LoadErrRec = try LoadErrRec.initRetry(gpa, .{ .view = 1, .code = -21, .url = "https://a.test/", .msg = "ERR_NETWORK_CHANGED" });
    var cert: ?CertRec = null;
    var load_error: ?LoadErrRec = null;
    loadStarted(gpa, &cert, &load_error, "https://a.test/");
    try std.testing.expect(retry != null);
    try std.testing.expectEqual(@as(i32, -21), retry.?.wire().code);
    navigationRequested(gpa, &cert, &load_error, &retry);
    try std.testing.expect(retry == null);
    navigationRequested(gpa, &cert, &load_error, &retry);
}

test "a navigation request forgets how the last one ended, but not the certificate the page stands on" {
    const gpa = std.testing.allocator;
    const ev = proto.EvCertError{ .view = 1, .code = -202, .url = "https://10.0.0.1/", .host = "10.0.0.1", .msg = "CERT", .subject = "", .issuer = "", .fingerprint = "" };
    for ([_]CertVerdict{ .pending, .refused, .accepted }) |verdict| {
        var cert: ?CertRec = try CertRec.init(gpa, ev, verdict);
        defer if (cert) |*rec| rec.free(gpa);
        var load_error: ?LoadErrRec = try LoadErrRec.init(gpa, .{ .view = 1, .code = -20, .url = "https://refused.test/", .msg = "refused" });
        navigationRequested(gpa, &cert, &load_error, null);
        try std.testing.expect(load_error == null);
        try std.testing.expectEqual(verdict == .accepted, cert != null);
    }
    for ([_]struct { action: proto.NavAct, back: bool, fwd: bool, moves: bool }{
        .{ .action = .back, .back = true, .fwd = false, .moves = true },
        .{ .action = .back, .back = false, .fwd = true, .moves = false },
        .{ .action = .forward, .back = false, .fwd = true, .moves = true },
        .{ .action = .forward, .back = true, .fwd = false, .moves = false },
        .{ .action = .reload, .back = false, .fwd = false, .moves = true },
        .{ .action = .reload_no_cache, .back = false, .fwd = false, .moves = true },
        .{ .action = .stop, .back = true, .fwd = true, .moves = false },
    }) |case| try std.testing.expectEqual(case.moves, actionNavigates(case.action, case.back, case.fwd));
}
