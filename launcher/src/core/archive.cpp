// joyride launcher - archives through libarchive.
#include "archive.h"

#include <archive.h>
#include <archive_entry.h>

#include <filesystem>
#include <fstream>
#include <vector>

namespace fs = std::filesystem;

namespace jl {

static std::string lower(std::string s) {
    for (auto &c : s) c = (char)std::tolower((unsigned char)c);
    return s;
}

static bool readCString(std::ifstream &in, std::string &out, size_t maxLen = 512) {
    out.clear();
    char ch = 0;
    while (in.get(ch)) {
        if (ch == '\0') return true;
        if (out.size() >= maxLen) return false;
        out.push_back(ch);
    }
    return false;
}

// InstallShield Setup Launcher single-file .exe (e.g. Rockstar Classics GTA2INSTALLER.exe):
// PE overlay holds consecutive entries: name\0relpath\0version\0decimal_size\0<raw bytes>...
static bool extractInstallShieldLauncher(const std::string &path, const std::string &dest,
                                         std::string &err,
                                         const std::function<void(uint64_t, uint64_t)> &progress) {
    std::error_code sec;
    uint64_t fsize = fs::file_size(fs::path(path), sec);
    if (sec || fsize < 0x100) return false;

    std::ifstream in(fs::path(path), std::ios::binary);
    if (!in) return false;
    std::vector<uint8_t> hdr(4096);
    in.read(reinterpret_cast<char *>(hdr.data()), (std::streamsize)hdr.size());
    size_t got = (size_t)in.gcount();
    if (got < 0x40 || hdr[0] != 'M' || hdr[1] != 'Z') return false;
    uint32_t peOff = (uint32_t)hdr[0x3C] | ((uint32_t)hdr[0x3D] << 8) |
                     ((uint32_t)hdr[0x3E] << 16) | ((uint32_t)hdr[0x3F] << 24);
    if (peOff + 24 > got || hdr[peOff] != 'P' || hdr[peOff + 1] != 'E' ||
        hdr[peOff + 2] != 0 || hdr[peOff + 3] != 0) return false;

    uint16_t nsec = (uint16_t)(hdr[peOff + 6] | (hdr[peOff + 7] << 8));
    uint16_t optSz = (uint16_t)(hdr[peOff + 20] | (hdr[peOff + 21] << 8));
    uint32_t secOff = peOff + 24u + optSz;
    uint64_t overlayStart = 0;
    for (uint16_t i = 0; i < nsec && secOff + (uint32_t)(i + 1) * 40u <= got; i++) {
        size_t s = secOff + (size_t)i * 40u;
        uint32_t rawSz = (uint32_t)hdr[s + 16] | ((uint32_t)hdr[s + 17] << 8) |
                         ((uint32_t)hdr[s + 18] << 16) | ((uint32_t)hdr[s + 19] << 24);
        uint32_t rawPtr = (uint32_t)hdr[s + 20] | ((uint32_t)hdr[s + 21] << 8) |
                          ((uint32_t)hdr[s + 22] << 16) | ((uint32_t)hdr[s + 23] << 24);
        uint64_t end = (uint64_t)rawPtr + (uint64_t)rawSz;
        if (end > overlayStart) overlayStart = end;
    }
    if (overlayStart == 0 || overlayStart >= fsize) return false;

    struct Entry {
        std::string rel;
        uint64_t offset;
        uint64_t size;
    };
    std::vector<Entry> entries;
    in.clear();
    in.seekg((std::streamoff)overlayStart, std::ios::beg);
    while (in && (uint64_t)in.tellg() < fsize) {
        std::string name, rel, ver, szStr;
        if (!readCString(in, name) || !readCString(in, rel) ||
            !readCString(in, ver) || !readCString(in, szStr)) return false;
        if (name.empty() || rel.empty() || szStr.empty()) return false;
        for (char c : szStr) {
            if (c < '0' || c > '9') return false;
        }
        uint64_t sz = 0;
        try {
            sz = std::stoull(szStr);
        } catch (...) {
            return false;
        }
        uint64_t dataOff = (uint64_t)in.tellg();
        if (sz > fsize - dataOff) return false;
        entries.push_back({ rel, dataOff, sz });
        in.seekg((std::streamoff)(dataOff + sz), std::ios::beg);
    }
    if (entries.empty() || !in || (uint64_t)in.tellg() != fsize) return false;

    uint64_t total = 0, done = 0;
    for (const auto &e : entries) total += e.size;
    std::vector<char> buf(1 << 18);
    for (const auto &e : entries) {
        std::string relName = e.rel;
        for (auto &c : relName) if (c == '\\') c = '/';
        fs::path rel = fs::path(lower(relName)).lexically_normal();
        if (rel.empty() || rel.is_absolute() || *rel.begin() == "..") continue;
        fs::path outPath = fs::path(dest) / rel;
        std::error_code ec;
        fs::create_directories(outPath.parent_path(), ec);
        std::ofstream out(outPath, std::ios::binary);
        if (!out) {
            err = "cannot write " + outPath.string();
            return false;
        }
        in.clear();
        in.seekg((std::streamoff)e.offset, std::ios::beg);
        uint64_t rem = e.size;
        while (rem > 0) {
            size_t chunk = (size_t)std::min<uint64_t>(rem, buf.size());
            in.read(buf.data(), (std::streamsize)chunk);
            if (!in) {
                err = "short read extracting " + e.rel + " from " + path;
                return false;
            }
            out.write(buf.data(), (std::streamsize)chunk);
            if (!out) {
                err = "write failed extracting " + e.rel;
                return false;
            }
            rem -= chunk;
            done += chunk;
            if (progress && total) progress(done, total);
        }
    }
    return true;
}

bool extractArchive(const std::string &path, const std::string &dest, std::string &err,
                    const std::function<void(uint64_t, uint64_t)> &progress) {
    struct archive *a = archive_read_new();
    archive_read_support_format_zip_seekable(a);     // reads the central directory: a stub in front is fine
    archive_read_support_format_iso9660(a);
    archive_read_support_format_7zip(a);
    archive_read_support_format_tar(a);
    archive_read_support_filter_all(a);
#ifdef _WIN32
    // the wide one: the narrow one opens by the code page (games.h)
    if (archive_read_open_filename_w(a, fs::path(path).wstring().c_str(), 1 << 16) != ARCHIVE_OK) {
#else
    if (archive_read_open_filename(a, path.c_str(), 1 << 16) != ARCHIVE_OK) {
#endif
        std::string laErr = path + ": " + archive_error_string(a);
        archive_read_free(a);
        if (extractInstallShieldLauncher(path, dest, err, progress)) return true;
        if (err.empty()) err = laErr;
        return false;
    }
    std::error_code sec;
    uint64_t total = fs::file_size(fs::path(path), sec), done = 0;   // bytes out against the file's size: near enough
    struct archive_entry *e;
    std::vector<char> buf(1 << 16);
    bool ok = true;
    int r;
    while ((r = archive_read_next_header(a, &e)) == ARCHIVE_OK) {
        const char *pn = archive_entry_pathname_utf8(e);    // UTF-8, as the paths here are
        if (!pn) pn = archive_entry_pathname(e);
        std::string name = pn ? pn : "";
        for (auto &c : name) if (c == '\\') c = '/';
        fs::path rel = fs::path(lower(name)).lexically_normal();
        if (name.empty() || rel.is_absolute() || (!rel.empty() && *rel.begin() == "..")) continue;
        fs::path out = fs::path(dest) / rel;
        std::error_code ec;
        if (archive_entry_filetype(e) == AE_IFDIR) { fs::create_directories(out, ec); continue; }
        if (archive_entry_filetype(e) != AE_IFREG) continue;
        fs::create_directories(out.parent_path(), ec);
        std::ofstream o(out, std::ios::binary);
        la_ssize_t n;
        while ((n = archive_read_data(a, buf.data(), buf.size())) > 0) {
            o.write(buf.data(), n);
            done += (uint64_t)n;
        }
        if (n < 0 || !o) { err = "cannot extract " + name + ": " + (n < 0 ? archive_error_string(a) : "write failed"); ok = false; break; }
        if (progress) progress(std::min(done, total), total);
    }
    if (ok && r != ARCHIVE_EOF) { err = path + ": " + archive_error_string(a); ok = false; }
    archive_read_free(a);
    return ok;
}

}  // namespace jl
