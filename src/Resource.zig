//! Metadata describing a resource, along with the bundle slice information
//! or file/folder location of the resource.

/// Old resources might have a uid longer than 10 which does not
/// fit into a u64. These are cleaned up as they are encountered.
pub const max_uid_length = 10;
pub const max_filename_length = 1024 * 2;

/// Describes a resource. This inforation may be loaded from a
/// directory of files or a bundle of files (archive).
pub const Resource = @This();

/// A randomly generated unique resource uid.
uid: u64,

/// A deprecated resource is marked not visible.
visible: bool,

/// Date of resource ingestion.
date: usize,

/// A brief string describing the copyright ownership. Use this to track
/// the ownership of contents of a resource bundle.
copyright: ?[]const u8,

/// Optional link to the original source of a resource.
link: ?[]const u8,

/// A resource should have one or more "file names" or "descriptions" through
/// which this resource can be retrieved.
sentences: ArrayList([]const u8),

/// The type of data found in this resource.
resource: Type,

/// Describes how to read this resource data.
location: union(DataType) {
    folder: struct {
        /// Directory containing the file.
        dir: std.Io.Dir,

        /// Name of on disk file.
        filename: [:0]const u8,
    },
    bundle: struct {
        bundle: std.Io.File,

        /// Bundle file that contains this resource. Held in an arena string
        /// bucket. No need to free.
        filename: [:0]const u8,

        /// Bundle file byte offset for this resource.
        offset: u64,

        /// Bundle file byte length for this resource.
        size: usize = 0,
    },
    unknown: void,
},

/// Describes how to read the resource contents.
const DataType = enum {
    /// `Resource` data is a file in a folder.
    folder,
    /// `Resource` data is a slice of a bundle.
    bundle,
    /// `Resource` struct is not yet initialised.
    unknown,
};

pub const empty: Resource = .{
    .uid = 0,
    .visible = true,
    .resource = .unknown,
    .date = 0,
    .copyright = null,
    .link = null,
    .sentences = .empty,
    .location = .unknown,
};

/// Create a `Resource` initialised with the `.empty` placeholder settings.
pub fn create(allocator: Allocator) Allocator.Error!*Resource {
    const resource = try allocator.create(Resource);
    errdefer allocator.destroy(resource);
    resource.* = .empty;
    return resource;
}

/// `deinit` and `destroy` a `create`d resource object.
pub fn destroy(self: *Resource, allocator: Allocator) void {
    self.deinit(allocator);
    allocator.destroy(self);
}

/// Free any memory allocated by this object.
pub fn deinit(self: *Resource, allocator: Allocator) void {
    for (self.sentences.items) |s| {
        allocator.free(s);
    }
    self.sentences.deinit(allocator);
    self.* = undefined;
}

/// Load a resources metadata and metadata file.
pub fn initFromFolder(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    folder: std.Io.Dir,
    filename: []const u8,
    file_name_part: []const u8,
    file_type: Type,
    string_bucket: *StringBucket,
) (error{OutOfMemory} || Resources.Error || std.Io.File.StatError || std.Io.File.OpenError || std.fmt.BufPrintError)!Resource {
    var uid: usize = 0;
    var date: usize = 0;
    var copyright: ?[]const u8 = null;
    var link: ?[]const u8 = null;
    var visible: bool = true;
    var sentences: std.ArrayList([]const u8) = .empty;
    errdefer sentences.deinit(arena);

    std.debug.assert(filename.len > 0);

    if (file_type == .wav) {
        if (extract_wav_name(filename)) |sentence| {
            const sentence_nfc = try Normalize.nfc(gpa, sentence);
            defer sentence_nfc.deinit(gpa);
            try addSentence(arena, &sentences, sentence_nfc.slice);
        }
    }

    // Check if there is a metadata file to load.
    var buf: [max_filename_length]u8 = undefined;
    const metadata_file = std.fmt.bufPrint(&buf, "{s}.txt", .{file_name_part}) catch return error.FilenameTooLong;
    const source_data = folder.readFileAlloc(io, metadata_file, gpa, .unlimited) catch |e| {
        if (e != error.FileNotFound) return error.ReadMetadataFailed;
        if (uid == 0 and file_type == .wav) {
            uid = try hashUid(io, folder, file_name_part, filename);
        }
        return .{
            .uid = uid,
            .visible = visible,
            .date = date,
            .copyright = copyright,
            .link = link,
            .sentences = sentences,
            .resource = file_type,
            .location = .{ .folder = .{
                .dir = folder,
                .filename = try string_bucket.addZ(filename),
            } },
        };
    };
    defer gpa.free(source_data);
    const data_nfc = try Normalize.nfc(gpa, source_data);
    defer data_nfc.deinit(gpa);

    if (source_data.len != data_nfc.slice.len) {
        warn("metadata file {s} is not nfc.", .{metadata_file});
        writeFile(io, folder, filename, data_nfc.slice) catch {
            warn("update metadata file {s} to nfc failed.", .{metadata_file});
        };
    }

    var text = data_nfc.slice;

    while (text.len > 0) {

        // Read the field
        while (text.len > 0 and isWhitespace(text[0])) {
            text = text[1..];
        }
        if (text.len == 0) break;
        const field = text[0];
        text = text[1..];
        while (text.len > 0 and (isWhitespace(text[0]) or text[0] == ':' or text[0] == '=')) {
            text = text[1..];
        }

        var eov: usize = 0;
        var end_candidate: usize = 0;
        while (text.len > eov and text[eov] != '\n' and text[eov] != '\r') {
            if (!isWhitespace(text[eov])) end_candidate = eov + 1;
            eov += 1;
        }
        const value = text[0..end_candidate];
        text = text[eov..];
        if (value.len == 0) continue;

        switch (field) {
            's', 'S' => try addSentence(arena, &sentences, value),
            'c', 'C' => copyright = try string_bucket.add(value),
            'v', 'V' => visible = isTrue(value),
            'd', 'D' => date = std.fmt.parseInt(usize, value, 10) catch return error.ReadMetadataFailed,
            'l', 'L' => link = try arena.dupe(u8, value),
            'i', 'I' => {
                if (value.len > max_uid_length) {
                    uid = base62.decode(u64, value[0..max_uid_length]) catch {
                        return error.InvalidResourceUID;
                    };
                    continue;
                } else {
                    uid = base62.decode(u64, value) catch {
                        return error.InvalidResourceUID;
                    };
                }
                if (uid == 0) return error.InvalidResourceUID;
            },
            else => {
                err("Unexpected field {c} in metadata.", .{field});
                err("Unexpected field in data: {s}", .{data_nfc.slice});
                return error.ReadMetadataFailed;
            },
        }
    }

    return .{
        .uid = uid,
        .visible = visible,
        .date = date,
        .copyright = copyright,
        .link = link,
        .sentences = sentences,
        .resource = file_type,
        .location = .{ .folder = .{
            .dir = folder,
            .filename = try string_bucket.addZ(filename),
        } },
    };
}

/// Form a uid from the name of the file and the size of the file. Not
/// perfect, but it is faster than continually hashing entire files
fn hashUid(
    io: std.Io,
    folder: std.Io.Dir,
    file_name_part: []const u8,
    filename: []const u8,
) (std.Io.File.StatError || std.Io.File.OpenError)!u64 {
    var buff: [40]u8 = undefined;
    const stat = try folder.statFile(io, filename, .{ .follow_symlinks = false });
    const size_info = try std.fmt.bufPrint(&buff, "{d}", .{stat.size});
    var sha256 = std.crypto.hash.sha2.Sha256.init(.{});
    sha256.update(file_name_part);
    sha256.update(size_info);
    const data = sha256.finalResult();
    return @bitCast(data[0..8].*);
}

/// Attach a sentence to this resource, ensuring that no duplicate
/// sentences are added. If non-significant punctuation is found at the
/// end of this sentence, also attach a non punctuated version.
fn addSentence(
    allocator: Allocator,
    sentences: *std.ArrayList([]const u8),
    text: []const u8,
) (error{MetadataMissing} || Allocator.Error)!void {
    if (text.len == 0) return error.MetadataMissing;

    var found = false;
    for (sentences.items) |i| {
        if (std.mem.eql(u8, text, i)) {
            found = true;
            break;
        }
    }
    if (!found)
        try sentences.append(allocator, try allocator.dupe(u8, text));

    if (trimSentence(text)) |trim| {
        if (trim.len > 0) {
            found = false;
            for (sentences.items) |i| {
                if (std.mem.eql(u8, trim, i)) {
                    found = true;
                    break;
                }
            }
            if (!found)
                try sentences.append(allocator, try allocator.dupe(u8, trim));
        }
    }
}

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\r' or c == '\t';
}

fn isTrue(text: []const u8) bool {
    return std.ascii.eqlIgnoreCase(text, "true") or
        std.ascii.eqlIgnoreCase(text, "yes") or
        std.ascii.eqlIgnoreCase(text, "y") or
        std.ascii.eqlIgnoreCase(text, "1");
}

fn removeExtension(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0) {
        if (end + 6 < path.len) break;
        if (path[end - 1] == '.')
            return path[0 .. end - 1];
        end -= 1;
    }
    return path;
}

/// Compare two `Resource` items by `uid`.
pub fn lessThan(_: ?[]const u8, self: *Resource, other: *Resource) bool {
    return self.uid < other.uid;
}

/// Wav files don't have metadata files, so the metadata is extracted
/// from the file name itself.
fn extract_wav_name(text: []const u8) ?[]const u8 {
    var last_dot: ?usize = null;
    for (0..text.len) |i| {
        if (text[i] == '.') last_dot = i;
    }
    var end = if (last_dot != null) last_dot.? else text.len;
    while (end > 0 and isDigit(text[end - 1])) end = end - 1;

    var first_tilde: ?usize = null;
    for (0..end) |i| {
        if (text[i] == '~') {
            if (first_tilde != null) return null;
            first_tilde = i + 1;
        }
    }
    if (first_tilde != null and first_tilde.? < text.len and isDigit(text[first_tilde.?])) return null;
    var start = if (first_tilde != null) first_tilde.? else 0;

    for (start..end) |i| {
        if (text[i] == '/' or text[i] == '\\')
            start = i + 1;
    }

    if (start == end) return null;
    return text[start..end];
}

inline fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Remove trailing punctuation that doesn't have meaning impliations.
/// i.e. remove full stop and comma, but leave question mark.
///
/// There may be an argument for keeping exclamation mark.
pub fn trimSentence(sentence: []const u8) ?[]const u8 {
    var trimmed: []const u8 = sentence;
    while (true) {
        const last = trimmed[trimmed.len - 1];

        if (last == '.' or last == ',' or last == '!' or last == ':' or last == ';') {
            trimmed.len -= 1;
            continue;
        }
        if (std.mem.endsWith(u8, trimmed, "·")) {
            trimmed.len -= "·".len;
            continue;
        }
        break;
    }
    if (trimmed.len == sentence.len)
        return null;
    return trimmed;
}

/// Write a file to a folder by first successfully writing the data into a
/// tempory file, then replacing the destination file.
pub fn writeFile(
    io: std.Io,
    folder: std.Io.Dir,
    filename: []const u8,
    data: []const u8,
) (Allocator.Error || std.Io.Writer.Error || std.Io.File.OpenError || std.Io.Dir.RenameError || std.Io.File.Writer.Error)!void {
    var buffer: [16]u8 = undefined;
    const tmp_filename = random.random_string(&buffer);
    const file = folder.createFile(io, tmp_filename, .{ .read = false, .truncate = true }) catch |e| {
        err("Failed to open file for writing: {s}. {any}", .{ filename, e });
        return e;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    try std.Io.Dir.rename(folder, tmp_filename, folder, filename, io);
}

pub fn cache_has_file(
    io: std.Io,
    folder: std.Io.Dir,
    filename: []const u8,
) (std.Io.File.StatError || std.Io.Dir.StatFileError)!?usize {
    const stat = folder.statFile(io, filename, .{ .follow_symlinks = false }) catch |f| {
        if (f == error.FileNotFound) return null;
        return f;
    };
    return stat.size;
}

test "read resource info" {
    const text = "i:f43ih\nd:202309072345\nc:copy\ns:ὁ ἄρτος.\nv:true\n\n";
    var data = Parser.init(text);
    const element = try Setting.next(&data);
    try expect(element != null);
    try expectEqual(.uid, element.?.setting);
    try expectEqualStrings("f43ih", element.?.value);
    const element2 = try Setting.next(&data);
    try expect(element2 != null);
    try expectEqual(.date, element2.?.setting);
    try expectEqualStrings("202309072345", element2.?.value);
}

test "read resource info space" {
    const text = " i:f43ih  \n\r\nd:   202309072345   \nc:copy\ns:ὁ ἄρτος.\nv:true\n\n";
    var data = Parser.init(text);
    const element = try Setting.next(&data);
    try expect(element != null);
    try expectEqual(.uid, element.?.setting);
    try expectEqualStrings("f43ih", element.?.value);
    const element2 = try Setting.next(&data);
    try expect(element2 != null);
    try expectEqual(.date, element2.?.setting);
    try expectEqualStrings("202309072345", element2.?.value);
}

test "test_write_file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const data = "this is a test\n";
    const filename = "test.dat";

    try writeFile(io, tmp.dir, filename, data);
    const read = try tmp.dir.readFileAlloc(io, filename, gpa, .unlimited);

    defer std.testing.allocator.free(read);
    try expectEqualStrings(data, read);
}

test "removeExtension" {
    try expectEqualStrings("fish", removeExtension("fish.a"));
    try expectEqualStrings("fish", removeExtension("fish.aa"));
    try expectEqualStrings("fish", removeExtension("fish.aaa"));
    try expectEqualStrings("fish", removeExtension("fish.aaaa"));
    try expectEqualStrings("fish", removeExtension("fish.aaaaa"));
    try expectEqualStrings("fish2", removeExtension("fish2.aaaaa"));
    try expectEqualStrings("fish22", removeExtension("fish22.aaaaa"));
    try expectEqualStrings("fish", removeExtension("fish"));
    try expectEqualStrings("fish.head", removeExtension("fish.head.txt"));
    try expectEqualStrings("o", removeExtension("o"));
    try expectEqualStrings("/happy/fish", removeExtension("/happy/fish"));
    try expectEqualStrings("/ha.ppy/fish", removeExtension("/ha.ppy/fish"));
    try expectEqualStrings("/happy/fish", removeExtension("/happy/fish.js"));
    try expectEqualStrings("c:\\happy\\fish", removeExtension("c:\\happy\\fish.txt"));
}

test "addSentence" {
    const allocator = std.testing.allocator;

    var sentences: std.ArrayList([]const u8) = .empty;
    defer sentences.deinit(allocator);
    defer for (sentences.items) |s| allocator.free(s);

    try addSentence(allocator, &sentences, "The fish.");

    try expectEqual(2, sentences.items.len);
    try expectEqualStrings("The fish.", sentences.items[0]);
    try expectEqualStrings("The fish", sentences.items[1]);
}

test "wav_filename" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var resources: Resources = try .init(gpa, io);
    defer resources.deinit();

    {
        const name = extract_wav_name("fish9.wav");
        try expectEqualStrings("fish", name.?);
    }
    {
        const name = extract_wav_name("fish9");
        try expectEqualStrings("fish", name.?);
    }
    {
        const name = extract_wav_name("fish");
        try expectEqualStrings("fish", name.?);
    }
    {
        const name = extract_wav_name("fish.wav");
        try expectEqualStrings("fish", name.?);
    }
    {
        const name = extract_wav_name("/bin/fish.wav");
        try expectEqualStrings("fish", name.?);
    }
    {
        const name = extract_wav_name("./bin/fish.wav");
        try expectEqualStrings("fish", name.?);
    }
    {
        const name = extract_wav_name("c:\\bin\\fish.wav");
        try expectEqualStrings("fish", name.?);
    }
    {
        const name = extract_wav_name("ἀρτος.wav");
        try expectEqualStrings("ἀρτος", name.?);
    }
    {
        const name = extract_wav_name("jay~ἀρτος.wav");
        try expectEqualStrings("ἀρτος", name.?);
    }
    {
        const name = extract_wav_name("jay~ἀρτος~2.wav");
        try expectEqual(null, name);
    }
    {
        const name = extract_wav_name("jay2~ἀρτος~2.wav");
        try expectEqual(null, name);
    }
    {
        const name = extract_wav_name("other~ἀρτος~2.wav");
        try expectEqual(null, name);
    }
    {
        const name = extract_wav_name("other~ἀρτος.wav");
        try expectEqualStrings("ἀρτος", name.?);
    }
    {
        const name = extract_wav_name("jay~εἷς κύων. δύο ἄνδρες.wav");
        try expectEqualStrings("εἷς κύων. δύο ἄνδρες", name.?);
    }
    try expectEqualStrings("dr.wa", extract_wav_name("j~dr.wa.txt").?);
    try expectEqualStrings("dr.wa", extract_wav_name("j~dr.wa2.txt").?);
    try expectEqualStrings("dr.wa", extract_wav_name("/var/j~dr.wa2.txt").?);
    try expectEqual(null, extract_wav_name(""));
    try expectEqual(null, extract_wav_name("2"));
    try expectEqual(null, extract_wav_name("jay~fish~2.txt"));
    try expectEqual(null, extract_wav_name("jay~f ish~2.txt"));
}

fn mockResource(io: std.Io, tmpDir: std.Io.Dir, name: []const u8, metadata: []const u8) !void {
    var buffer: [100]u8 = undefined;
    var filename = try std.mem.print(&buffer, "{s}.jpg", .{name});
    try tmpDir.writeFile(io, .{ .sub_path = filename, .data = metadata });
    filename = try std.mem.print(&buffer, "{s}.txt", .{name});
    try tmpDir.writeFile(io, .{ .sub_path = filename, .data = metadata });
}

test "init" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();
    var bucket: StringBucket = .init(gpa);
    defer bucket.deinit();

    {
        try mockResource(io, tmpDir.dir, "test1", "v:y\nd:1010\n");
        var r: Resource = try .initFromFolder(gpa, gpa, io, tmpDir.dir, "test1.jpg", "test1", .jpg, &bucket);
        defer r.deinit(gpa);
        try expectEqual(true, r.visible);
        try expectEqual(1010, r.date);
    }
    {
        try mockResource(io, tmpDir.dir, "test2", "v:n\nd:1010");
        var r: Resource = try .initFromFolder(gpa, gpa, io, tmpDir.dir, "test2.jpg", "test2", .jpg, &bucket);
        defer r.deinit(gpa);
        try expectEqual(false, r.visible);
        try expectEqual(1010, r.date);
    }
    {
        try mockResource(io, tmpDir.dir, "test3", "c:bob\ni:12ab");
        var r: Resource = try .initFromFolder(gpa, gpa, io, tmpDir.dir, "test3.jpg", "test3", .jpg, &bucket);
        defer r.deinit(gpa);
        try expectEqual(true, r.visible);
        try expect(r.copyright != null);
        try expectEqualStrings("bob", r.copyright.?);
        try expectEqual(6538201, r.uid);
        try expectEqual(0, r.date);
    }

    {
        try mockResource(io, tmpDir.dir, "test4", "v: 0 \nd:20260102030405 ");
        var r: Resource = try .initFromFolder(gpa, gpa, io, tmpDir.dir, "test4.jpg", "test4", .jpg, &bucket);
        defer r.deinit(gpa);
        try expectEqual(false, r.visible);
        try expectEqual(20260102030405, r.date);
    }
    {
        try mockResource(io, tmpDir.dir, "test5", "s: fish \rs:cat dog\nv: true \nd:1010 ");
        var r: Resource = try .initFromFolder(gpa, gpa, io, tmpDir.dir, "test5.jpg", "test5", .jpg, &bucket);
        defer r.deinit(gpa);
        try expectEqual(true, r.visible);
        try expectEqual(1010, r.date);
        try expectEqual(2, r.sentences.items.len);
        try expectEqualStrings("fish", r.sentences.items[0]);
        try expectEqualStrings("cat dog", r.sentences.items[1]);
    }
}

const std = @import("std");
const err = std.log.err;
const warn = std.log.warn;
const debug = std.log.debug;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;

const Normalize = @import("Normalize");
const Parser = @import("praxis").Parser;

const base62 = @import("root.zig").base62;
const random = @import("root.zig").random;
const Setting = @import("Setting.zig");
const Type = @import("root.zig").Type;
const Resources = @import("Resources.zig");

const StringBucket = @import("StringBucket.zig");
