// holen-torrentd — process-isolated BitTorrent helper for Holen.
// JSON-lines protocol: requests on stdin, responses/events on stdout.
// Nothing is written to stderr (the app never reads its stderr pipe).
// Engine: libtorrent-rasterbar (BSD-3-Clause). Payload lands only in the
// per-task staging directory supplied by the app.

#include "libtorrent/alert_types.hpp"
#include "libtorrent/error_code.hpp"
#include "libtorrent/info_hash.hpp"
#include "libtorrent/load_torrent.hpp"
#include "libtorrent/magnet_uri.hpp"
#include "libtorrent/session.hpp"
#include "libtorrent/settings_pack.hpp"
#include "libtorrent/torrent_handle.hpp"
#include "libtorrent/torrent_info.hpp"
#include "libtorrent/torrent_status.hpp"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <ctime>
#include <filesystem>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace lt = libtorrent;
namespace fs = std::filesystem;

// ---------- minimal JSON ----------

struct Json {
    enum Type { Null, Bool, Int, Double, String, Array, Object } type = Null;
    bool boolean = false;
    long long integer = 0;
    double real = 0;
    std::string str;
    std::vector<Json> arr;
    std::map<std::string, Json> obj;

    static Json makeBool(bool b) { Json j; j.type = Bool; j.boolean = b; return j; }
    static Json makeString(std::string s) { Json j; j.type = String; j.str = std::move(s); return j; }
    const Json* find(const std::string& key) const {
        if (type != Object) return nullptr;
        auto it = obj.find(key);
        return it == obj.end() ? nullptr : &it->second;
    }
    std::string stringOr(const std::string& key, const std::string& fallback = "") const {
        const Json* v = find(key);
        return (v && v->type == String) ? v->str : fallback;
    }
    bool boolOr(const std::string& key, bool fallback = false) const {
        const Json* v = find(key);
        return (v && v->type == Bool) ? v->boolean : fallback;
    }
};

struct Parser {
    const char* p;
    const char* end;
    void skipWs() { while (p < end && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) ++p; }
    bool consume(char c) { skipWs(); if (p < end && *p == c) { ++p; return true; } return false; }
    bool word(const char* w) {
        size_t n = 0;
        while (w[n]) ++n;
        if (static_cast<size_t>(end - p) >= n && std::string(p, p + n) == w) { p += n; return true; }
        return false;
    }
    static void appendUtf8(std::string& out, unsigned cp) {
        if (cp < 0x80) out += static_cast<char>(cp);
        else if (cp < 0x800) {
            out += static_cast<char>(0xC0 | (cp >> 6));
            out += static_cast<char>(0x80 | (cp & 0x3F));
        } else {
            out += static_cast<char>(0xE0 | (cp >> 12));
            out += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
            out += static_cast<char>(0x80 | (cp & 0x3F));
        }
    }
    bool parseHex4(unsigned& value) {
        value = 0;
        if (end - p < 4) return false;
        for (int i = 0; i < 4; ++i) {
            char c = *p++;
            value <<= 4;
            if (c >= '0' && c <= '9') value += c - '0';
            else if (c >= 'a' && c <= 'f') value += 10 + c - 'a';
            else if (c >= 'A' && c <= 'F') value += 10 + c - 'A';
            else return false;
        }
        return true;
    }
    Json parseValue() {
        skipWs();
        if (p >= end) return Json{};
        char c = *p;
        if (c == '{') {
            ++p;
            Json j; j.type = Json::Object;
            if (consume('}')) return j;
            while (p < end) {
                Json key = parseValue();
                if (!consume(':')) break;
                Json val = parseValue();
                j.obj[key.str] = val;
                if (consume(',')) continue;
                consume('}');
                break;
            }
            return j;
        }
        if (c == '[') {
            ++p;
            Json j; j.type = Json::Array;
            if (consume(']')) return j;
            while (p < end) {
                j.arr.push_back(parseValue());
                if (consume(',')) continue;
                consume(']');
                break;
            }
            return j;
        }
        if (c == '"') {
            ++p;
            Json j; j.type = Json::String;
            while (p < end && *p != '"') {
                char ch = *p++;
                if (ch == '\\' && p < end) {
                    char e = *p++;
                    switch (e) {
                        case 'n': j.str += '\n'; break;
                        case 't': j.str += '\t'; break;
                        case 'r': j.str += '\r'; break;
                        case 'b': j.str += '\b'; break;
                        case 'f': j.str += '\f'; break;
                        case 'u': {
                            unsigned cp = 0;
                            if (parseHex4(cp)) {
                                if (cp >= 0xD800 && cp <= 0xDBFF && end - p >= 6 && p[0] == '\\' && p[1] == 'u') {
                                    p += 2;
                                    unsigned lo = 0;
                                    if (parseHex4(lo) && lo >= 0xDC00 && lo <= 0xDFFF) cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                                }
                                appendUtf8(j.str, cp);
                            }
                            break;
                        }
                        default: j.str += e; break;
                    }
                } else {
                    j.str += ch;
                }
            }
            if (p < end) ++p;
            return j;
        }
        if (word("true")) return Json::makeBool(true);
        if (word("false")) return Json::makeBool(false);
        if (word("null")) return Json{};
        Json j;
        const char* start = p;
        bool isDouble = false;
        if (p < end && *p == '-') ++p;
        while (p < end && (std::isdigit(static_cast<unsigned char>(*p)) || *p == '.' || *p == 'e' || *p == 'E' || *p == '+' || *p == '-')) {
            if (*p == '.' || *p == 'e' || *p == 'E') isDouble = true;
            ++p;
        }
        std::string token(start, p);
        try {
            if (isDouble) { j.type = Json::Double; j.real = std::stod(token); }
            else { j.type = Json::Int; j.integer = std::stoll(token); }
        } catch (...) { j.type = Json::Null; }
        return j;
    }
};

Json parseJson(const std::string& text) {
    Parser parser{text.data(), text.data() + text.size()};
    return parser.parseValue();
}

std::string jsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 2);
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out += static_cast<char>(c);
                }
        }
    }
    return out;
}

std::string jsonString(const std::string& s) { return "\"" + jsonEscape(s) + "\""; }

std::string fileUrl(const std::string& path) {
    std::string out = "file://";
    for (unsigned char c : path) {
        if (c == ' ' || c == '#' || c == '?' || c == '%' || c < 0x20) {
            char buf[8];
            std::snprintf(buf, sizeof(buf), "%%%02X", c);
            out += buf;
        } else {
            out += static_cast<char>(c);
        }
    }
    return out;
}

std::string iso8601(std::time_t t) {
    std::tm tmv{};
    gmtime_r(&t, &tmv);
    char buf[32];
    std::strftime(buf, sizeof(buf), "%Y-%m-%dT%H:%M:%SZ", &tmv);
    return buf;
}

std::string urlDecode(const std::string& s) {
    std::string out;
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] == '%' && i + 2 < s.size() && std::isxdigit(static_cast<unsigned char>(s[i + 1])) && std::isxdigit(static_cast<unsigned char>(s[i + 2]))) {
            auto hexVal = [](char c) -> int {
                if (c >= '0' && c <= '9') return c - '0';
                if (c >= 'a' && c <= 'f') return 10 + c - 'a';
                return 10 + c - 'A';
            };
            out += static_cast<char>(hexVal(s[i + 1]) * 16 + hexVal(s[i + 2]));
            i += 2;
        } else if (s[i] == '+') {
            out += ' ';
        } else {
            out += s[i];
        }
    }
    return out;
}

std::string magnetDisplayName(const std::string& uri) {
    const std::string dn = "&dn=";
    size_t pos = uri.find(dn);
    if (pos == std::string::npos) {
        if (uri.rfind("magnet:?", 0) == 0) {
            size_t alt = uri.find("dn=");
            if (alt == std::string::npos) return "";
            pos = alt - 1;
        } else {
            return "";
        }
    }
    size_t start = pos + dn.size();
    size_t stop = uri.find('&', start);
    return urlDecode(uri.substr(start, stop == std::string::npos ? std::string::npos : stop - start));
}

std::string hexEncode(const std::string& raw) {
    static constexpr char digits[] = "0123456789abcdef";
    std::string out;
    out.reserve(raw.size() * 2);
    for (unsigned char c : raw) {
        out += digits[c >> 4];
        out += digits[c & 0x0F];
    }
    return out;
}

std::string hexOf(const lt::sha1_hash& h) { return hexEncode(h.to_string()); }
std::string hexOf(const lt::sha256_hash& h) { return hexEncode(h.to_string()); }

std::string envOr(const char* name, const std::string& fallback) {
    const char* v = std::getenv(name);
    return (v && *v) ? std::string(v) : fallback;
}

// ---------- task records ----------

struct Record {
    std::string id;
    lt::torrent_handle handle;
    std::string sourceKind;   // "magnet" or "torrentFile"
    std::string sourceValue;  // magnet URI or torrent file path
    std::string stagingDir;
    std::string destinationDir;
    std::string fallbackName;
    std::string infoHash;
    std::time_t addedAt = 0;
    std::time_t completedAt = 0;
    bool failed = false;
    std::string errorMessage;
    std::string lastSnapshot;
};

std::string stateName(const lt::torrent_status& st, const Record& rec) {
    if (rec.failed) return "failed";
    if (st.errc) return "failed";
    if (st.flags & lt::torrent_flags::paused) return "paused";
    switch (st.state) {
        case lt::torrent_status::checking_files: return "verifying";
        case lt::torrent_status::downloading_metadata: return "fetchingMetadata";
        case lt::torrent_status::downloading: return "downloading";
        case lt::torrent_status::finished: return "completed";
        case lt::torrent_status::seeding: return "seeding";
        case lt::torrent_status::checking_resume_data: return "verifying";
        default: return "queued";
    }
}

std::string snapshotJson(Record& rec) {
    lt::torrent_status st{};
    bool haveStatus = false;
    if (rec.handle.is_valid()) {
        st = rec.handle.status();
        haveStatus = true;
    }
    std::shared_ptr<const lt::torrent_info> ti;
    if (rec.handle.is_valid()) ti = rec.handle.torrent_file();

    std::string name = ti ? ti->name() : rec.fallbackName;
    if (name.empty()) name = "Torrent";

    std::string infoHash = rec.infoHash;
    if (rec.handle.is_valid()) {
        lt::info_hash_t ih = rec.handle.info_hashes();
        if (ih.has_v1()) infoHash = hexOf(ih.v1);
        else if (ih.has_v2()) infoHash = hexOf(ih.v2);
    }

    long long totalPieces = 0;
    long long verifiedPieces = 0;
    long long pieceLength = 0;
    bool havePieces = false;
    bool haveBitfield = false;
    std::string bitfieldJson;
    if (ti) {
        totalPieces = ti->num_pieces();
        pieceLength = ti->piece_length();
        havePieces = true;
        const lt::typed_bitfield<lt::piece_index_t>* bits = nullptr;
        if (haveStatus && static_cast<long long>(st.verified_pieces.size()) == totalPieces) bits = &st.verified_pieces;
        else if (haveStatus && static_cast<long long>(st.pieces.size()) == totalPieces) bits = &st.pieces;
        if (bits) {
            haveBitfield = true;
            bitfieldJson = "[";
            for (long long i = 0; i < totalPieces; ++i) {
                bool v = (*bits)[lt::piece_index_t(static_cast<int>(i))];
                if (v) ++verifiedPieces;
                if (i) bitfieldJson += ",";
                bitfieldJson += v ? "true" : "false";
            }
            bitfieldJson += "]";
        } else if (haveStatus) {
            verifiedPieces = static_cast<long long>(st.progress * static_cast<double>(totalPieces));
        }
    }

    std::string state = haveStatus ? stateName(st, rec) : (rec.failed ? "failed" : "fetchingMetadata");
    if ((state == "completed" || state == "seeding") && rec.completedAt == 0) {
        rec.completedAt = std::time(nullptr);
    }

    long long totalBytes = 0;
    if (ti) totalBytes = ti->total_size();
    else if (haveStatus && st.total_wanted > 0) totalBytes = st.total_wanted;

    long long downloaded = 0;
    long long uploaded = 0;
    long long downRate = 0;
    long long upRate = 0;
    long long peers = 0;
    long long seeds = 0;
    if (haveStatus) {
        downloaded = st.total_wanted_done > 0 ? st.total_wanted_done : st.total_done;
        uploaded = st.all_time_upload;
        downRate = st.download_payload_rate;
        upRate = st.upload_payload_rate;
        peers = st.num_peers;
        seeds = st.num_seeds;
    }

    std::string errorMessage = rec.errorMessage;
    if (errorMessage.empty() && haveStatus && st.errc) errorMessage = st.errc.message();

    std::string out = "{";
    out += "\"id\":" + jsonString(rec.id);
    if (!infoHash.empty()) out += ",\"infoHash\":" + jsonString(infoHash);
    out += ",\"name\":" + jsonString(name);
    if (rec.sourceKind == "magnet") {
        out += ",\"source\":{\"magnet\":{\"_0\":" + jsonString(rec.sourceValue) + "}}";
    } else {
        out += ",\"source\":{\"torrentFile\":{\"_0\":" + jsonString(fileUrl(rec.sourceValue)) + "}}";
    }
    out += ",\"state\":" + jsonString(state);
    out += ",\"pieceProgress\":{\"totalPieces\":" + std::to_string(totalPieces);
    out += ",\"verifiedPieces\":" + std::to_string(verifiedPieces);
    if (havePieces && pieceLength > 0) out += ",\"pieceLength\":" + std::to_string(pieceLength);
    if (haveBitfield) out += ",\"verifiedBitfield\":" + bitfieldJson;
    out += "}";
    if (totalBytes > 0) out += ",\"totalBytes\":" + std::to_string(totalBytes);
    out += ",\"downloadedBytes\":" + std::to_string(downloaded);
    out += ",\"uploadedBytes\":" + std::to_string(uploaded);
    out += ",\"downloadBytesPerSecond\":" + std::to_string(downRate);
    out += ",\"uploadBytesPerSecond\":" + std::to_string(upRate);
    out += ",\"connectedPeers\":" + std::to_string(peers);
    out += ",\"connectedSeeds\":" + std::to_string(seeds);
    out += ",\"stagingDirectory\":" + jsonString(fileUrl(rec.stagingDir));
    out += ",\"destinationDirectory\":" + jsonString(fileUrl(rec.destinationDir));
    out += ",\"addedAt\":" + jsonString(iso8601(rec.addedAt));
    if (rec.completedAt) out += ",\"completedAt\":" + jsonString(iso8601(rec.completedAt));
    if (state == "failed") {
        if (!errorMessage.empty()) out += ",\"errorMessage\":" + jsonString(errorMessage);
        else out += ",\"errorMessage\":\"Torrent failed\"";
    }
    out += "}";
    return out;
}

void writeLine(const std::string& line) {
    std::cout << line << "\n";
    std::cout.flush();
}

std::string responseJson(const std::string& requestID, bool ok, const std::string& taskJson, const std::string& error) {
    std::string out = "{\"type\":\"response\",\"requestID\":" + jsonString(requestID);
    out += ",\"ok\":";
    out += ok ? "true" : "false";
    if (ok && !taskJson.empty()) out += ",\"task\":" + taskJson;
    if (!ok) out += ",\"error\":" + jsonString(error);
    out += "}";
    return out;
}

// ---------- main loop ----------

int main() {
    std::ios::sync_with_stdio(false);
    std::cin.tie(nullptr);

    lt::settings_pack pack;
    pack.set_int(lt::settings_pack::alert_mask, lt::alert::all_categories);
    pack.set_str(lt::settings_pack::user_agent, "Holen/1.0 (libtorrent)");
    pack.set_str(lt::settings_pack::listen_interfaces,
                 envOr("HOLEN_TORRENTD_LISTEN", "0.0.0.0:6881,[::]:6881"));
    pack.set_bool(lt::settings_pack::enable_dht, true);
    pack.set_bool(lt::settings_pack::enable_lsd, true);
    pack.set_bool(lt::settings_pack::enable_upnp, true);
    pack.set_bool(lt::settings_pack::enable_natpmp, true);
    pack.set_bool(lt::settings_pack::allow_multiple_connections_per_ip, true);

    lt::session session(pack);

    std::queue<std::string> incoming;
    std::mutex incomingMutex;
    bool inputClosed = false;
    std::thread reader([&]() {
        std::string line;
        while (std::getline(std::cin, line)) {
            if (line.empty()) continue;
            std::lock_guard<std::mutex> lock(incomingMutex);
            incoming.push(line);
        }
        std::lock_guard<std::mutex> lock(incomingMutex);
        inputClosed = true;
    });

    std::vector<Record> records;
    auto findRecord = [&](const std::string& id) -> Record* {
        for (auto& rec : records) if (rec.id == id) return &rec;
        return nullptr;
    };

    auto processRequest = [&](const Json& req) {
        std::string requestID = req.stringOr("requestID");
        std::string command = req.stringOr("command");
        std::string taskID = req.stringOr("taskID");

        if (command == "add_magnet" || command == "add_torrent_file") {
            std::string staging = req.stringOr("stagingDirectory");
            std::string destination = req.stringOr("destinationDirectory");
            bool startPaused = req.boolOr("startPaused", false);
            std::error_code fec;
            if (!staging.empty()) fs::create_directories(staging, fec);

            lt::add_torrent_params params;
            std::string sourceKind;
            std::string sourceValue;
            std::string fallbackName;
            std::string infoHash;

            if (command == "add_magnet") {
                sourceValue = req.stringOr("magnetURI");
                sourceKind = "magnet";
                lt::error_code ec;
                params = lt::parse_magnet_uri(sourceValue, ec);
                if (ec) {
                    writeLine(responseJson(requestID, false, "", "Invalid magnet link: " + ec.message()));
                    return;
                }
                if (params.info_hashes.has_v1()) infoHash = hexOf(params.info_hashes.v1);
                else if (params.info_hashes.has_v2()) infoHash = hexOf(params.info_hashes.v2);
                fallbackName = magnetDisplayName(sourceValue);
                if (fallbackName.empty() && infoHash.size() >= 8) fallbackName = "Torrent " + infoHash.substr(0, 8);
                if (fallbackName.empty()) fallbackName = "Torrent";
            } else {
                sourceValue = req.stringOr("torrentFilePath");
                sourceKind = "torrentFile";
                try {
                    params = lt::load_torrent_file(sourceValue);
                } catch (const std::exception& e) {
                    writeLine(responseJson(requestID, false, "", "Invalid torrent file: " + std::string(e.what())));
                    return;
                }
                if (params.info_hashes.has_v1()) infoHash = hexOf(params.info_hashes.v1);
                else if (params.info_hashes.has_v2()) infoHash = hexOf(params.info_hashes.v2);
                if (params.ti) fallbackName = params.ti->name();
                if (fallbackName.empty()) fallbackName = "Torrent";
            }

            params.save_path = staging;
            if (startPaused) {
                params.flags |= lt::torrent_flags::paused;
                params.flags &= ~lt::torrent_flags::auto_managed;
            } else {
                params.flags &= ~lt::torrent_flags::paused;
            }
            Record rec;
            rec.id = taskID.empty() ? "task" : taskID;
            rec.sourceKind = sourceKind;
            rec.sourceValue = sourceValue;
            rec.stagingDir = staging;
            rec.destinationDir = destination;
            rec.fallbackName = fallbackName;
            rec.infoHash = infoHash;
            rec.addedAt = std::time(nullptr);
            rec.handle = session.add_torrent(params);
            if (!startPaused && rec.handle.is_valid()) rec.handle.resume();
            std::string snap = snapshotJson(rec);
            rec.lastSnapshot = snap;
            records.push_back(std::move(rec));
            writeLine(responseJson(requestID, true, snap, ""));
            return;
        }

        if (command == "pause" || command == "resume" || command == "remove") {
            Record* rec = findRecord(taskID);
            if (!rec) {
                writeLine(responseJson(requestID, false, "", "Unknown torrent task"));
                return;
            }
            if (command == "pause") {
                if (rec->handle.is_valid()) {
                    rec->handle.pause();
                    rec->handle.unset_flags(lt::torrent_flags::auto_managed);
                }
                std::string snap = snapshotJson(*rec);
                rec->lastSnapshot = snap;
                writeLine(responseJson(requestID, true, snap, ""));
                return;
            }
            if (command == "resume") {
                rec->failed = false;
                rec->errorMessage.clear();
                if (rec->handle.is_valid()) {
                    rec->handle.set_flags(lt::torrent_flags::auto_managed);
                    rec->handle.resume();
                }
                std::string snap = snapshotJson(*rec);
                rec->lastSnapshot = snap;
                writeLine(responseJson(requestID, true, snap, ""));
                return;
            }
            // remove
            bool deleteData = req.boolOr("deleteData", false);
            if (rec->handle.is_valid()) {
                if (deleteData) session.remove_torrent(rec->handle, lt::session_handle::delete_files);
                else session.remove_torrent(rec->handle);
            }
            records.erase(std::remove_if(records.begin(), records.end(),
                                         [&](const Record& r) { return r.id == taskID; }),
                          records.end());
            writeLine(responseJson(requestID, true, "", ""));
            return;
        }

        writeLine(responseJson(requestID, false, "", "Unknown command: " + command));
    };

    while (true) {
        // Drain queued requests.
        bool gotAny = false;
        while (true) {
            std::string line;
            {
                std::lock_guard<std::mutex> lock(incomingMutex);
                if (incoming.empty()) break;
                line = incoming.front();
                incoming.pop();
                gotAny = true;
            }
            processRequest(parseJson(line));
        }

        // Drain alerts (only to notice errors and completions; task state is
        // recomputed from torrent_status each pass).
        std::vector<lt::alert*> alerts;
        session.pop_alerts(&alerts);
        for (lt::alert* a : alerts) {
            if (auto* ea = dynamic_cast<lt::torrent_error_alert*>(a)) {
                for (auto& rec : records) {
                    if (rec.handle == ea->handle) {
                        rec.failed = true;
                        rec.errorMessage = ea->error.message();
                    }
                }
            } else if (auto* fa = dynamic_cast<lt::torrent_finished_alert*>(a)) {
                for (auto& rec : records) {
                    if (rec.handle == fa->handle && rec.completedAt == 0) {
                        rec.completedAt = std::time(nullptr);
                    }
                }
            }
            // libtorrent 2.1 owns popped alerts; do not delete them.
            (void)a;
        }

        // Emit changed task snapshots as events.
        for (auto& rec : records) {
            std::string snap = snapshotJson(rec);
            if (snap != rec.lastSnapshot) {
                rec.lastSnapshot = snap;
                writeLine("{\"type\":\"event\",\"task\":" + snap + "}");
            }
        }

        bool closed;
        {
            std::lock_guard<std::mutex> lock(incomingMutex);
            closed = inputClosed && incoming.empty();
        }
        if (closed) break;
        if (!gotAny) std::this_thread::sleep_for(std::chrono::milliseconds(60));
    }

    reader.join();
    return 0;
}
