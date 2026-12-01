// logdump.cpp - oec log-dump: decode and merge 64-byte log records from several files.
#include "oec.h"
#include <algorithm>
#include <cstring>

namespace oec {

// oec log-dump [--offset NS] FILE [[--offset NS] FILE ...] [--kind K,..] [--comp ex,tr,cl] [--rel] [--no-merge]
// --offset applies to the next FILE: added to its timestamps before merging (the components'
// clocks are not synchronised; merging across components is approximate).
int cmd_logdump(std::vector<std::string>& a) {
  struct File {
    std::string path;
    int64_t offset = 0;
    std::vector<tp::LogRecord> recs;
  };
  std::vector<File> files;
  std::vector<int> kinds;
  std::vector<int> comps;
  bool rel = false, merge = true, raw = false;
  int64_t pending_off = 0;
  for (size_t i = 0; i < a.size(); i++) {
    const std::string& s = a[i];
    auto need = [&](const char* n) -> const std::string& {
      if (i + 1 >= a.size()) {
        fprintf(stderr, "oec log-dump: %s needs a value\n", n);
        exit(2);
      }
      return a[++i];
    };
    if (s == "--offset") {
      const std::string& v = need("--offset");
      char* e;
      pending_off = strtoll(v.c_str(), &e, 10);
      if (*e || v.empty()) return fprintf(stderr, "oec log-dump: bad --offset %s\n", v.c_str()), 2;
    } else if (s == "--kind") {
      for (auto& k : split(need("--kind"), ',')) {
        uint32_t v;
        if (!parse_u32(k, v) || v > 255) return fprintf(stderr, "oec log-dump: bad --kind %s\n", k.c_str()), 2;
        kinds.push_back(int(v));
      }
    } else if (s == "--comp") {
      for (auto& k : split(need("--comp"), ',')) {
        int v = k == "ex" ? tp::kCompExchange : k == "tr" ? tp::kCompTrader : k == "cl" ? tp::kCompClient : 0;
        if (!v) return fprintf(stderr, "oec log-dump: bad --comp %s (ex,tr,cl)\n", k.c_str()), 2;
        comps.push_back(v);
      }
    } else if (s == "--rel") {
      rel = true;
    } else if (s == "--no-merge") {
      merge = false;
    } else if (s == "--raw") {
      raw = true;
    } else if (s.size() > 1 && s[0] == '-' && s != "-") {
      return fprintf(stderr, "oec log-dump: unknown option %s\n", s.c_str()), 2;
    } else {
      File f;
      f.path = s;
      f.offset = pending_off;
      pending_off = 0;
      files.push_back(f);
    }
  }
  if (files.empty()) {
    fputs(cmd_usage("log-dump").c_str(), stderr);
    return 2;
  }
  int rc = 0;
  for (auto& f : files) {
    FILE* in = f.path == "-" ? stdin : fopen(f.path.c_str(), "rb");
    if (!in) {
      fprintf(stderr, "oec log-dump: cannot open %s\n", f.path.c_str());
      return 1;
    }
    tp::LogRecord r;
    size_t n;
    while ((n = fread(&r, 1, sizeof r, in)) == sizeof r) f.recs.push_back(r);
    if (n) {
      fprintf(stderr, "oec log-dump: %s: %zu trailing bytes ignored (not a multiple of 64)\n", f.path.c_str(), n);
      rc = 1;
    }
    if (in != stdin) fclose(in);
    // Log sequence gaps (dropped records) per component within the file.
    std::map<int, uint32_t> last;
    uint64_t gaps = 0, lost = 0;
    for (auto& x : f.recs) {
      auto it = last.find(x.component);
      if (it != last.end() && x.log_seq != it->second + 1) {
        if (x.log_seq > it->second + 1) gaps++, lost += x.log_seq - it->second - 1;
        else if (x.log_seq <= it->second && x.log_seq != 1) gaps++;  // went back (new run appended: seq 1)
      }
      last[x.component] = x.log_seq;
    }
    fprintf(stderr, "%s: %zu records%s", f.path.c_str(), f.recs.size(),
            f.offset ? (", offset " + std::to_string(f.offset) + " ns").c_str() : "");
    if (gaps) fprintf(stderr, ", WARNING %llu log_seq gaps (%llu records lost): replay is not exact",
                      (unsigned long long)gaps, (unsigned long long)lost);
    fprintf(stderr, "\n");
  }
  struct Ref {
    uint64_t ts;
    uint32_t file, idx;
  };
  std::vector<Ref> all;
  for (uint32_t fi = 0; fi < files.size(); fi++)
    for (uint32_t i = 0; i < files[fi].recs.size(); i++) {
      auto& r = files[fi].recs[i];
      if (!kinds.empty() && std::find(kinds.begin(), kinds.end(), r.kind) == kinds.end()) continue;
      if (!comps.empty() && std::find(comps.begin(), comps.end(), r.component) == comps.end()) continue;
      all.push_back({uint64_t(int64_t(r.ts) + files[fi].offset), fi, i});
    }
  // Stable: equal timestamps keep file order, and inside a file the log_seq order.
  if (merge)
    std::stable_sort(all.begin(), all.end(), [](const Ref& x, const Ref& y) { return x.ts < y.ts; });
  uint64_t t0 = all.empty() ? 0 : all.front().ts;
  if (!merge)
    for (auto& x : all) t0 = std::min(t0, x.ts);
  for (auto& x : all) {
    auto r = files[x.file].recs[x.idx];
    r.ts = x.ts;
    std::string line = fmt_log(r);
    if (rel) {  // replace the absolute ts with +seconds from the first record
      size_t sp = line.find(' ');
      char b[40];
      snprintf(b, sizeof b, "+%.9f", (x.ts - t0) / 1e9);
      line = b + line.substr(sp);
    }
    if (files.size() > 1) printf("[%u] ", x.file);
    printf("%s\n", line.c_str());
    if (raw) {
      const uint8_t* p = reinterpret_cast<const uint8_t*>(&files[x.file].recs[x.idx]);
      printf("    ");
      for (int i = 0; i < 64; i++) printf("%02x%s", p[i], i % 16 == 15 ? (i == 63 ? "\n" : "\n    ") : i % 4 == 3 ? " " : "");
    }
  }
  return rc;
}

}  // namespace oec
