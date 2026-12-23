// SPDX-License-Identifier: GPL-3.0-or-later
// Offline fixed-work optimizer, adapted from the supplied opt4 review
// prototype. Only reads the local exporter format. Prices here rank proposals,
// never reported times. The build must pass the production Lua replay before
// use. Keep a fixed iteration budget so processor speed does not set the route.
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <random>
#include <set>
#include <sstream>
#include <string>
#include <tuple>
#include <unordered_map>
#include <vector>
using namespace std;
typedef uint64_t u64;
typedef vector<int> VI;
static const float INF = 1e9f;
struct Pt {
  int z;
  double x, y;
};
struct Ob {
  int p, fights;
  double secs;
  int lo, hi, npc, item, src;
  vector<pair<int, int>> share;
};
struct Qu {
  int exempt = 0;
  int id, lvl, ql, minl, maxl, xp, combat, maxuse;
  double ts;
  int gp, tp, excl, parent, dis, until, start;
  vector<Ob> o;
  vector<VI> pre;
  VI kids;
  VI desc;
};
static vector<Qu> Q;
static vector<Pt> P;
static unordered_map<int, int> qi;
static double SPD[2] = {7, 9.1}, GF = 1.3;
static int SPLV = 20;
struct Nd {
  int z;
  double x, y;
  int fl;
};
static vector<Nd> N;
struct Ed {
  int a, b;
  double c;
  int k;
};
static vector<Ed> E;
static map<int, pair<double, double>> Z;
static VI inns;
static int homeP;
static int XPN[64];
static unordered_map<int, unordered_map<u64, double>> W;
static bool hasW = false;
static map<tuple<int, long, long>, int> pidx;
static int pt(int z, double x, double y) {
  auto k = make_tuple(z, lround(x * 10000), lround(y * 10000));
  auto it = pidx.find(k);
  if (it != pidx.end())
    return it->second;
  int i = P.size();
  P.push_back({z, x, y});
  pidx[k] = i;
  return i;
}
static int code(double x, double y) {
  return (int)floor(x * 100 + 0.5) * 10001 + (int)floor(y * 100 + 0.5);
}
struct Row {
  int code;
  double x, y;
};
static unordered_map<int, vector<Row>> ORG;
static double yards(int z, double ax, double ay, double bx, double by) {
  auto it = Z.find(z);
  double sx = 1000, sy = 1000;
  if (it != Z.end()) {
    sx = it->second.first;
    sy = it->second.second;
  }
  double dx = (bx - ax) / 100 * sx, dy = (by - ay) / 100 * sy;
  return sqrt(dx * dx + dy * dy);
}
static double ground(int z, double ax, double ay, double bx, double by,
                     double sp) {
  double d = yards(z, ax, ay, bx, by);
  if (hasW) {
    auto w = W.find(z);
    if (w != W.end()) {
      int a = code(ax, ay), b = code(bx, by);
      double extra = 0;
      auto f = w->second.find(((u64)a << 32) | (unsigned)b);
      double c = -1;
      if (f != w->second.end())
        c = f->second;
      else if (d >= 40) {
        auto &rows = ORG[z];
        double best = 1e18;
        auto dm = Z[z];
        double px = ax * dm.first / 100, py = ay * dm.second / 100;
        bool own = false;
        for (auto &r : rows)
          if (r.code == a) {
            own = true;
            break;
          }
        if (!own)
          for (auto &r : rows) {
            double q = (r.x - px) * (r.x - px) + (r.y - py) * (r.y - py);
            if (q <= 64 && q < best) {
              auto g = w->second.find(((u64)r.code << 32) | (unsigned)b);
              if (g != w->second.end()) {
                best = q;
                c = g->second;
                extra = sqrt(q);
              }
            }
          }
      }
      if (c >= 0) {
        double y = max(d, floor(c / 1e6) * 0.1 + extra),
               wet = min(y, fmod(c, 1e6) * 0.1);
        return (y - wet) / sp + wet / min(sp, 14.0 / 3);
      }
    }
  }
  return d * GF / sp;
}
static int nP, nF;
static VI FN;
static vector<float> D0[2], UP[2], DN[2], TA[2], DIR[2];
static vector<VI> nearF;
static vector<double> FE;
struct FFc {
  vector<float> f[2];
};
static thread_local unordered_map<u64, FFc> ffc;
static void prep() {
  int n = N.size();
  nP = P.size();
  for (int i = 0; i < n; i++)
    if (N[i].fl)
      FN.push_back(i);
  nF = FN.size();
  if (nF > 64) {
    fprintf(stderr, "too many flight nodes %d\n", nF);
    exit(1);
  }
  VI fi(n, -1);
  for (int i = 0; i < nF; i++)
    fi[FN[i]] = i;
  FE.assign(nF * nF, 1e9);
  for (auto &e : E)
    if (e.k == 1 && fi[e.a] >= 0 && fi[e.b] >= 0)
      FE[fi[e.a] * nF + fi[e.b]] = min(FE[fi[e.a] * nF + fi[e.b]], e.c);
  for (int s = 0; s < 2; s++) {
    auto &D = D0[s];
    D.assign(n * n, INF);
    for (int i = 0; i < n; i++)
      D[i * n + i] = 0;
    for (auto &e : E)
      if (e.k != 1)
        D[e.a * n + e.b] = min(D[e.a * n + e.b], (float)e.c);
    for (int i = 0; i < n; i++)
      for (int j = 0; j < n; j++)
        if (i != j && N[i].z == N[j].z)
          D[i * n + j] =
              min(D[i * n + j], (float)ground(N[i].z, N[i].x, N[i].y, N[j].x,
                                              N[j].y, SPD[s]));
    for (int k = 0; k < n; k++)
      for (int i = 0; i < n; i++) {
        float a = D[i * n + k];
        if (a < INF)
          for (int j = 0; j < n; j++)
            D[i * n + j] = min(D[i * n + j], a + D[k * n + j]);
      }
    map<int, VI> nz;
    for (int i = 0; i < n; i++)
      nz[N[i].z].push_back(i);
    vector<float> up(nP * (size_t)n, INF), wk(nP * (size_t)n, INF);
    for (int p = 0; p < nP; p++)
      for (int a : nz[P[p].z]) {
        float w = ground(P[p].z, P[p].x, P[p].y, N[a].x, N[a].y, SPD[s]);
        wk[p * (size_t)n + a] =
            ground(P[p].z, N[a].x, N[a].y, P[p].x, P[p].y, SPD[s]);
        for (int j = 0; j < n; j++)
          up[p * (size_t)n + j] = min(up[p * (size_t)n + j], w + D[a * n + j]);
      }
    UP[s].assign(nP * (size_t)nF, INF);
    DN[s].assign(nF * (size_t)nP, INF);
    for (int p = 0; p < nP; p++)
      for (int f = 0; f < nF; f++) {
        UP[s][p * nF + f] = up[p * (size_t)n + FN[f]];
        float b = INF;
        for (int a : nz[P[p].z])
          b = min(b, D[FN[f] * n + a] + wk[p * (size_t)n + a]);
        DN[s][f * (size_t)nP + p] = b;
      }
    DIR[s].assign(nP * (size_t)nP, INF);
    for (int p = 0; p < nP; p++)
      for (int q = 0; q < nP; q++) {
        float b = INF;
        if (p == q)
          b = 0;
        else {
          if (P[p].z == P[q].z)
            b = ground(P[p].z, P[p].x, P[p].y, P[q].x, P[q].y, SPD[s]);
          if (b > 60)
            for (int a : nz[P[q].z])
              b = min(b, up[p * (size_t)n + a] + wk[q * (size_t)n + a]);
        }
        DIR[s][p * (size_t)nP + q] = b;
      }
    vector<float> ff(nF * nF, INF);
    for (int i = 0; i < nF; i++)
      for (int j = 0; j < nF; j++)
        ff[i * nF + j] =
            i == j ? 0 : min(D[FN[i] * n + FN[j]], (float)FE[i * nF + j]);
    for (int k = 0; k < nF; k++)
      for (int i = 0; i < nF; i++)
        for (int j = 0; j < nF; j++)
          ff[i * nF + j] = min(ff[i * nF + j], ff[i * nF + k] + ff[k * nF + j]);
    TA[s] = DIR[s];
    for (int p = 0; p < nP; p++) {
      vector<float> A(nF, INF);
      for (int g = 0; g < nF; g++)
        for (int f = 0; f < nF; f++)
          A[g] = min(A[g], UP[s][p * nF + f] + ff[f * nF + g]);
      for (int q = 0; q < nP; q++) {
        float b = TA[s][p * (size_t)nP + q];
        if (b > 60)
          for (int g = 0; g < nF; g++)
            b = min(b, A[g] + DN[s][g * (size_t)nP + q]);
        TA[s][p * (size_t)nP + q] = b;
      }
    }
  }
  nearF.assign(nP, VI());
  for (int p = 0; p < nP; p++) {
    vector<pair<double, int>> v;
    for (int f = 0; f < nF; f++)
      if (N[FN[f]].z == P[p].z) {
        double d = yards(P[p].z, P[p].x, P[p].y, N[FN[f]].x, N[FN[f]].y);
        if (d <= 200)
          v.push_back({d, f});
      }
    sort(v.begin(), v.end());
    for (auto &k : v)
      nearF[p].push_back(k.second);
  }
}
static VI fnP; // point index of each flight node
static const vector<float> &ffs(u64 m, int s) {
  if (ffc.size() > 2048)
    ffc.clear();
  auto &c = ffc[m];
  if (c.f[0].empty()) {
    int n = N.size();
    for (int t = 0; t < 2; t++) {
      auto &ff = c.f[t];
      ff.assign(nF * nF, INF);
      VI k;
      for (int i = 0; i < nF; i++)
        if (m >> i & 1)
          k.push_back(i);
      for (int i : k)
        for (int j : k)
          ff[i * nF + j] =
              i == j ? 0 : min(D0[t][FN[i] * n + FN[j]], (float)FE[i * nF + j]);
      for (int a : k)
        for (int i : k)
          for (int j : k)
            ff[i * nF + j] =
                min(ff[i * nF + j], ff[i * nF + a] + ff[a * nF + j]);
    }
  }
  return c.f[s];
}
static inline float travel(int p, int q, int s, u64 m) {
  float d = DIR[s][p * (size_t)nP + q];
  float lo = TA[s][p * (size_t)nP + q];
  if (d <= lo + 0.01f)
    return d;
  // A visit proposal replays almost all the same legs. This process
  // loads a single world. A collision only evicts the previous price.
  struct FlightMemo {
    u64 mask;
    int p = -1, q, speed;
    float result;
  };
  static FlightMemo memo[65536];
  auto &hit = memo[(size_t(p) * 17471 + q + s * 94757 + 17 * m) % 65536];
  if (hit.p == p && hit.q == q && hit.speed == s && hit.mask == m)
    return hit.result;
  const auto &ff = ffs(m, s);
  int k[64], n = 0;
  for (u64 r = m; r; r &= r - 1)
    k[n++] = __builtin_ctzll(r);
  for (int i = 0; i < n; i++) {
    float a = UP[s][p * nF + k[i]];
    if (a >= d)
      continue;
    for (int j = 0; j < n; j++) {
      float c = a + ff[k[i] * nF + k[j]] + DN[s][k[j] * (size_t)nP + q];
      if (c < d)
        d = c;
    }
  }
  hit = {m, p, q, s, d};
  return d;
}
static int KX[64][70];

static int questxp(int base, int ql, int cl) {
  double m = 2 * (ql - cl) + 20;
  if (m < 1)
    m = 1;
  if (m > 10)
    m = 10;
  double xp = base * m / 10;
  if (xp <= 100)
    xp = 5 * floor((xp + 2) / 5);
  else if (xp <= 500)
    xp = 10 * floor((xp + 5) / 10);
  else if (xp <= 1000)
    xp = 25 * floor((xp + 12) / 25);
  else
    xp = 50 * floor((xp + 25) / 50);
  return (int)xp;
}
static int killxp(int L, int mob) {
  if (L >= 60)
    return 0;
  double base = 45 + 5 * L;
  auto R = [](double x) {
    double n = floor(x);
    if (x - n == 0.5)
      return (int)(n + fmod(n, 2.0));
    return (int)floor(x + 0.5);
  };
  if (mob >= L)
    return R(base * (20 + min(4, mob - L)) / 20);
  int gray = L <= 5 ? 0 : L <= 39 ? L - 5 - L / 10 : L - 1 - L / 5;
  if (mob <= gray)
    return 0;
  int zd = L < 8    ? 5
           : L < 10 ? 6
           : L < 12 ? 7
           : L < 16 ? 8
           : L < 20 ? 9
           : L < 30 ? 11
           : L < 40 ? 12
           : L < 45 ? 13
           : L < 50 ? 14
           : L < 55 ? 15
                    : 16;
  return R(base * (zd + mob - L) / zd);
}
// ---- route model. action = quest*16 + step (0 accept, 1..14 objective, 15
// turn in); binds are nQ*16+16*inn
static vector<int> deadline;
static int nQ, TARGET;
// Separate passes keep the short control search deterministic. The last pass
// prices repeated zone entries and time to 41 as secondary search costs.
enum class Pass { Initial, Visits, Campaign, Pace };
static Pass pass = Pass::Initial;
static constexpr int zoneCost = 170;
static bool limitedInsertion() {
  return pass == Pass::Campaign || pass == Pass::Pace;
}
static const double HMIN = 120, BINDS = 5;
// Keep three slots free during pool construction. In the final strict
// solo search we can borrow two, but still leave one for unexpected offers.
static int CAP = 17;
static bool NT = false;
static inline int apt(int a) {
  int q = a >> 4, k = a & 15;
  if (q >= nQ)
    return inns.at(q - nQ);
  return k == 0 ? Q[q].gp : k == 15 ? Q[q].tp : Q[q].o[k - 1].p;
}
static inline int win(int L) { return (L <= 4 ? 2 : 3); }
static bool triv(const Qu &u, int L) {
  if (L <= u.exempt)
    return false;
  double cap = L <= 10 ? min(100.0, XPN[L] * 0.01) : 100;
  if (L <= u.maxuse && u.xp > cap)
    return false;
  for (int k : u.desc)
    if (L <= Q[k].maxuse && Q[k].xp > cap)
      return false;
  return true;
}
// Repeated approaches to Wetlands, Western Plaguelands and Swamp of
// Sorrows. This is a search priority, never an instruction to visit.
static bool priorityZone(int z) { return z == 11 || z == 28 || z == 8; }
struct VisitCost {
  double weight = 0, entry = 0;
};
struct Ev {
  double burden = 0;
  double transfers = 0, field = 0, elapsed = 0;
  int missingXP = 0;
  int fights = 0;
  double early = 0, T = 1e18, travel = 0, work = 0;
  int end = 0, hearth = 0, zch = 0, bad = -1, why = 0, turn = 0;
  double sumlog = 0;
};
struct Wk {
  vector<uint8_t> st;
  vector<int> od;
  vector<float> sh;
  vector<int> lv, lg;
  vector<double> tm;
  vector<int> shoff;
  vector<double> tl;
  vector<uint8_t> hh;
  VI grp;
  VI xpv;
};
static VI shoff;
static int nSh;
static int nG = 0;
static VI gid;
static Ev eval(const VI &R, Wk &w, bool rec, double cut = 1e18,
               bool transfers = false, VisitCost area = {}) {
  Ev e;
  w.st.assign(nQ, 0);
  w.od.assign(nQ, 0);
  w.sh.assign(nSh, 0);
  w.grp.assign(nG + 1, 0);
  int n = R.size();
  if (rec) {
    w.lv.assign(n + 1, 0);
    w.lg.assign(n + 1, 0);
    w.tm.assign(n + 1, 0);
    w.tl.assign(n + 1, 0);
    w.hh.assign(n + 1, 0);
    w.xpv.assign(n + 1, 0);
  }
  int L = 1, xp = 0, pos = homeP, log = 0, home = homeP, lz = -1;
  int previous = homeP, previousField = homeP;
  double t = 0, rdy = 0, early = 0;
  u64 fm = 0;
  double doneAt = -1;
  auto gain = [&](int x, double at) {
    xp += x;
    while (L < 60 && xp >= XPN[L]) {
      xp -= XPN[L];
      L++;
      if (L == 41)
        early = at;
      if (L == TARGET && doneAt < 0)
        doneAt = at;
    }
  };
  auto learn = [&]() {
    for (;;) {
      int s = L >= SPLV;
      int f = -1;
      for (int g : nearF[pos])
        if (!(fm >> g & 1)) {
          f = g;
          break;
        }
      if (f < 0)
        return;
      float c = travel(pos, fnP[f], s, fm);
      t += c;
      e.travel += c;
      pos = fnP[f];
      fm |= 1ull << f;
    }
  };
  for (int i = 0; i < n; i++) {
    learn();
    int a = R[i], q = a >> 4, k = a & 15, p = apt(a), s = L >= SPLV;
    if (rec) {
      w.lv[i] = L;
      w.lg[i] = log;
      w.tm[i] = t;
      w.xpv[i] = xp;
    }
    float c = travel(pos, p, s, fm);
    bool h = false;
    if (t >= rdy && c > HMIN) {
      float g = 10 + travel(home, p, s, fm);
      if (c - g >= HMIN) {
        c = g;
        h = true;
      }
    }
    if (c >= INF / 2) {
      e.bad = i;
      e.why = 1;
      return e;
    }
    if (h) {
      rdy = t + 10 + 3600;
      e.hearth++;
    }
    t += c;
    e.travel += c;
    pos = p;
    if (rec) {
      w.tl[i] = c;
      w.hh[i] = h;
    }
    if (q >= nQ) {
      home = p;
      t += BINDS;
      continue;
    }
    if (P[p].z != lz) {
      if (lz >= 0) {
        e.zch++;
        if (transfers) {
          double d = TA[1][size_t(previous) * nP + p];
          e.transfers += d;
          if (priorityZone(P[p].z))
            e.burden += area.entry + area.weight * d;
          if (priorityZone(lz))
            e.burden += area.weight * d * 0.5;
        }
      }
      lz = P[p].z;
    }
    previous = p;
    Qu &u = Q[q];
    // Also price the tour of combat quests alone. Inserting courier and
    // town stops should not hide an expensive return to a field area.
    // Both projections use directed mature travel without a hearth. The
    // elapsed clock above always uses learned flights and real cooldowns.
    if (transfers && any_of(u.o.begin(), u.o.end(),
                            [](const Ob &o) { return o.fights > 0; })) {
      e.field += TA[1][size_t(previousField) * nP + p];
      if (P[p].z != P[previousField].z)
        e.field += 500;
      previousField = p;
    }
    if (k != 15 && L > deadline[a]) {
      e.bad = i;
      e.why = 13;
      return e;
    }
    if (k == 0) {
      if (w.st[q] || log >= CAP) {
        e.bad = i;
        e.why = 2;
        return e;
      }
      if (L < u.minl || u.ql > L + win(L) || (u.maxl > 0 && L > u.maxl) ||
          (NT && triv(u, L))) {
        e.bad = i;
        e.why = 3;
        return e;
      }
      for (auto &g : u.pre) {
        bool ok = false;
        for (int x : g)
          if (x >= 0 && w.st[x] == 2) {
            ok = true;
            break;
          }
        if (!ok) {
          e.bad = i;
          e.why = 4;
          return e;
        }
      }
      if (gid[q] >= 0 && w.grp[gid[q]]) {
        e.bad = i;
        e.why = 5;
        return e;
      }
      if (u.parent != -1) {
        int x = u.parent;
        if (x < 0 || w.st[x] != 1) {
          e.bad = i;
          e.why = 6;
          return e;
        }
      }
      if (u.dis >= 0 && w.st[u.dis]) {
        e.bad = i;
        e.why = 6;
        return e;
      }
      if (u.until >= 0 && w.st[u.until] == 2) {
        e.bad = i;
        e.why = 6;
        return e;
      }
      if (u.start != -1) {
        int x = u.start;
        if (x < 0 || !w.st[x]) {
          e.bad = i;
          e.why = 6;
          return e;
        }
      }
      w.st[q] = 1;
      log++;
    } else if (k == 15) {
      if (w.st[q] != 1 || w.od[q] != (1 << u.o.size()) - 1) {
        e.bad = i;
        e.why = 7;
        return e;
      }
      w.st[q] = 2;
      log--;
      if (gid[q] >= 0)
        w.grp[gid[q]]++;
      t += u.ts;
      e.work += u.ts;
      e.turn++;
      gain(questxp(u.xp, u.lvl, L), t);
    } else {
      Ob &o = u.o[k - 1];
      if (w.st[q] != 1 || (w.od[q] >> (k - 1) & 1)) {
        e.bad = i;
        e.why = 8;
        return e;
      }
      if (o.src != -1 && (o.src < 0 || w.st[o.src] != 2)) {
        e.bad = i;
        e.why = 9;
        return e;
      }
      w.od[q] |= 1 << (k - 1);
      if (o.fights > 0) {
        int cnt = max(0, o.fights - (int)(w.sh[shoff[q] + k - 1] + 0.5f));
        if (cnt > 0)
          for (auto &y : o.share)
            if (w.st[y.first] == 1 && !(w.od[y.first] >> y.second & 1)) {
              float &v = w.sh[shoff[y.first] + y.second];
              v = min((float)Q[y.first].o[y.second].fights, v + cnt);
            }
        e.fights += cnt;
        double sec = cnt * 20.0;
        for (int j = 1; j <= cnt; j++) {
          int mob = o.lo + (int)floor((j - 0.5) * (1 + o.hi - o.lo) / cnt);
          gain(KX[L][mob], t + sec * j / cnt);
        }
        t += sec;
        e.work += sec;
      } else {
        t += o.secs;
        e.work += o.secs;
      }
    }
    e.sumlog += log;
    if (doneAt >= 0) {
      if (i + 1 < n) {
        e.bad = i;
        e.why = 12;
        return e;
      }
      e.T = doneAt;
      e.early = early;
      if (pass == Pass::Pace)
        e.T += e.zch * zoneCost + early * 0.5;
      e.end = i + 1;
      if (rec) {
        w.lv[i + 1] = L;
        w.lg[i + 1] = log;
        w.tm[i + 1] = t;
      }
      return e;
    }
    if (t > cut) {
      e.bad = i;
      e.why = 10;
      return e;
    }
  }
  e.end = n;
  e.bad = n;
  e.why = 11;
  e.T = 1e17;
  double miss = XPN[L] - xp;
  for (int l = L + 1; l < TARGET; l++)
    miss += XPN[l];
  e.T = 1e12 + miss;
  e.missingXP = miss;
  e.elapsed = t;
  e.early = early;
  if (rec) {
    w.lv[n] = L;
    w.lg[n] = log;
    w.tm[n] = t;
  }
  return e;
}
static double estXp(int q, int L) {
  double x = questxp(Q[q].xp, Q[q].lvl, L);
  for (auto &o : Q[q].o)
    if (o.fights > 0)
      x += o.fights * KX[min(60, max(1, L))][(o.lo + o.hi) / 2];
  return x;
}
static double estWork(int q) {
  double t = Q[q].ts;
  for (auto &o : Q[q].o)
    t += o.fights > 0 ? o.fights * 20.0 : o.secs;
  return t;
}
struct Ins {
  double d = 1e18;
  int g[17];
  int k[17];
  int n = 0;
  int L = 1;
};
// Best insertion of quest q into R by dynamic programming over gaps, using the
// all-flights estimate.
static Ins best(const VI &R, const Wk &w, int q, int lo, mt19937 &r) {
  Ins best;
  Qu &u = Q[q];
  int m = u.o.size() + 2;
  int n = R.size();
  int acts[17], kk[17];
  kk[0] = 0;
  for (int i = 0; i < (int)u.o.size(); i++)
    kk[i + 1] = i + 1;
  kk[m - 1] = 15;
  if (m > 3)
    shuffle(kk + 1, kk + m - 1, r);
  for (int i = 0; i < m; i++)
    acts[i] = kk[i] == 0 ? u.gp : kk[i] == 15 ? u.tp : u.o[kk[i] - 1].p;
  static thread_local vector<float> f[17];
  static thread_local vector<int> fb[17], pj[17];
  // first gap where level gate holds
  int g0 = lo;
  while (g0 <= n) {
    int L = w.lv[min(g0, n)];
    if (L >= u.minl && u.ql <= L + win(L) && (u.maxl <= 0 || L <= u.maxl))
      break;
    g0++;
  }
  if (g0 > n)
    return best;
  for (int j = 0; j < m; j++) {
    f[j].assign(n + 2, INF);
    fb[j].assign(n + 2, -1);
    pj[j].assign(n + 2, -1);
  }
  // f[j][i]: best cost with actions 0..j placed, action j in gap <= i

  // Late refinements only need gaps close to the original quest window.
  int stop = n;
  if (limitedInsertion())
    while (stop > g0 && w.lv[stop] > deadline[q * 16] + 1)
      stop--;
  for (int i = g0; i <= stop; i++) {
    int s = w.lv[min(i, n)] >= SPLV;
    int a = i ? apt(R[i - 1]) : homeP;
    int b = i < n ? apt(R[i]) : -1;
    const float *TS = TA[s].data();
    float base = b >= 0 ? TS[a * (size_t)nP + b] : 0;
    int LG = w.lg[min(i, n)], LV = w.lv[min(i, n)];
    bool okA =
        LG < CAP && (u.maxl <= 0 || LV <= u.maxl) && !(NT && triv(u, LV));
    for (int j = 0; j < m; j++) {
      float bc = f[j][i - 1 >= 0 ? i - 1 : 0];
      int bb = i - 1 >= 0 ? fb[j][i - 1] : -1,
          bp = i - 1 >= 0 ? pj[j][i - 1] : -1;
      if (i == g0) {
        bc = INF;
        bb = bp = -1;
      }
      if (j < m - 1 && LG >= CAP) {
        bc = INF;
        bb = bp = -1;
      }
      if (kk[j] != 15 && LV > deadline[q * 16 + kk[j]]) {
        f[j][i] = bc;
        fb[j][i] = bb;
        pj[j][i] = bp;
        continue;
      }
      float chain = 0;
      for (int h = j; h >= 0; h--) { // actions h..j together in gap i
        if (kk[h] != 15 && LV > deadline[q * 16 + kk[h]])
          break;
        if (h < j)
          chain += TS[acts[h] * (size_t)nP + acts[h + 1]];
        float pre = h == 0 ? 0 : (i > g0 && LG < CAP ? f[h - 1][i - 1] : INF);
        if (pre >= INF)
          continue;
        if (h == 0 && !okA)
          continue;
        float c = pre + TS[a * (size_t)nP + acts[h]] + chain +
                  (b >= 0 ? TS[acts[j] * (size_t)nP + b] : 0) - base;
        if (c < bc) {
          bc = c;
          bb = i;
          bp = h;
        }
      }
      f[j][i] = bc;
      fb[j][i] = bb;
      pj[j][i] = bp;
    }
  }
  if (f[m - 1][stop] >= INF)
    return best;
  best.d = f[m - 1][stop];
  best.n = m;
  int j = m - 1, i = stop;
  while (j >= 0) {
    int g = fb[j][i], h = pj[j][i];
    if (g < 0) {
      best.d = 1e18;
      return best;
    }
    for (int x = h; x <= j; x++) {
      best.g[x] = g;
      best.k[x] = kk[x];
    }
    j = h - 1;
    i = g - 1;
  }
  best.L = w.lv[min(best.g[m - 1], n)];
  return best;
}
static void apply(VI &R, Wk &w, int q, const Ins &b) {
  VI S;
  S.reserve(R.size() + b.n);
  int j = 0;
  int n = R.size();
  vector<int> lv, lg;
  lv.reserve(n + b.n + 1);
  lg.reserve(n + b.n + 1);
  int open = 0;
  for (int i = 0; i <= n; i++) {
    while (j < b.n && b.g[j] == i) {
      S.push_back(q * 16 + b.k[j]);
      lv.push_back(w.lv[i]);
      lg.push_back(w.lg[i] + open);
      if (b.k[j] == 0)
        open = 1;
      if (b.k[j] == 15)
        open = 0;
      j++;
    }
    if (i < n)
      S.push_back(R[i]);
    lv.push_back(w.lv[i]);
    lg.push_back(w.lg[i] + open);
  }
  R.swap(S);
  w.lv.swap(lv);
  w.lg.swap(lg);
}
// Move a single action or a short visit without relocating its whole chain.
// Rank insertion gaps on a cheap all-flights matrix, then check every move
// on the actual learned graph from level one. Preserve the last reward.
static void polish(VI &path, int limit, int rounds, mt19937 &rng) {
  Wk live, probe;
  auto e = eval(path, live, true);
  double clock = e.T;
  const int n = path.size();
  if (n < 4)
    return;
  uniform_real_distribution<double> u(0, 1);
  VI trial;
  const bool pace = pass == Pass::Pace;
  const int slack = pace ? zoneCost : 5;
  for (int step = 0; step < rounds; step++) {
    int begin = int(u(rng) * (n - 1));
    // Bias towards expensive approaches and departures.
    for (int attempt = 0;
         attempt < 5 && live.tl[begin] + live.tl[begin + 1] < 100; attempt++)
      begin = int(u(rng) * (n - 1));
    const int zone = P[apt(path[begin])].z;
    int left = begin, right = begin + 1;
    int length = 1 + int((pace ? 38 : 18) * u(rng) * u(rng));
    if (u(rng) < 0.42)
      length = 1;
    while (right - left < length) {
      bool front = left > 0 && P[apt(path[left - 1])].z == zone;
      bool back = right < n - 1 && P[apt(path[right])].z == zone;
      if (!front && !back)
        break;
      if (front && (!back || u(rng) < 0.5))
        left--;
      else
        right++;
    }
    // Retain acceptance before work and the reward after it.
    int lo = max(0, left - 620), hi = min(n - 1, right + 620);
    for (int a = left; a < right; a++) {
      int q = path[a] >> 4;
      int k = path[a] & 15;
      for (int i = left - 1; i >= lo; i--)
        if ((path[i] >> 4) == q && (k == 15 || (path[i] & 15) == 0)) {
          lo = i + 1;
          break;
        }
      for (int i = right; i < hi; i++)
        if ((path[i] >> 4) == q && (k == 0 || (path[i] & 15) == 15)) {
          hi = i;
          break;
        }
    }
    if (lo == left && hi == right)
      continue;
    int first = apt(path[left]), last = apt(path[right - 1]);
    auto gap = [&](int i, int j) {
      int a = i ? apt(path[i - 1]) : homeP, b = apt(path[j]);
      const auto &t = TA[live.lv[i] >= SPLV];
      return t[a * (size_t)nP + first] + t[last * (size_t)nP + b] -
             t[a * (size_t)nP + b];
    };
    double price = gap(left, right);
    double best = price + slack;
    int at = -1;
    double noise = 1 + u(rng) * 90;
    for (int i = lo; i <= hi; i++) {
      if (i >= left && i <= right)
        continue;
      if (P[apt(path[i])].z != zone && (!i || P[apt(path[i - 1])].z != zone))
        continue;
      double cost = gap(i, i);
      if (cost > price + slack)
        continue;
      // Prefer joining a visit over creating another crossing.
      if (pace && i > 0 && P[apt(path[i - 1])].z == zone &&
          P[apt(path[i])].z == zone)
        cost -= zoneCost;
      cost += noise * u(rng);
      if (cost < best) {
        at = i;
        best = cost;
      }
    }
    if (at < 0)
      continue;
    trial = path;
    if (at < left)
      rotate(trial.begin() + at, trial.begin() + left, trial.begin() + right);
    else
      rotate(trial.begin() + left, trial.begin() + right, trial.begin() + at);
    auto test = eval(trial, probe, true, clock);
    if (test.fights > limit || test.T + 0.01 >= clock)
      continue;
    path.swap(trial);
    swap(live, probe);
    clock = test.T;
  }
}

// Delay a pickup until the next payout when the level or the log is
// the only reason a candidate cannot run. Never cross its own work.
static Ev deferPickup(VI &x, Wk &w, VisitCost area) {
  Ev r = eval(x, w, false, 1e18, true, area);
  for (int attempt = 0; attempt < 5 && (r.why == 2 || r.why == 3); attempt++) {
    int i = r.bad, j = i + 1, q = x[i] >> 4;
    if ((x[i] & 15) != 0)
      break;
    for (; j < int(x.size()) - 1 && j - i <= 20; j++) {
      if ((x[j] >> 4) == q)
        break;
      if ((x[j] & 15) == 15)
        break;
    }
    if (j >= int(x.size()) - 1 || j - i > 20 || (x[j] >> 4) == q ||
        (x[j] & 15) != 15)
      break;
    if (P[apt(x[i])].z != P[apt(x[j])].z)
      break;
    rotate(x.begin() + i, x.begin() + i + 1, x.begin() + j + 1);
    r = eval(x, w, false, 1e18, true, area);
  }
  return r;
}
struct VisitScore {
  int heat, crossing;
  double first41;
  double transferWeight = 0, fieldWeight = 0, xpPenalty = 0;
  VisitCost area{};
  double operator()(const Ev &v) const {
    return v.T + v.zch * crossing + v.early * first41 +
           v.transfers * transferWeight + v.field * fieldWeight + v.burden;
  }
};

// Group ready work with another visit and optimize the approaches between
// visits. The full level-one replay prices each candidate including inns.
static void visits(VI &path, int limit, int rounds, mt19937 &rng,
                   const VisitScore &goal) {
  Wk w, trial;
  const bool transfers = goal.transferWeight > 0;
  const bool focused = goal.area.weight > 0;
  Ev e = eval(path, w, true, 1e18, transfers, goal.area);
  const int n = path.size();
  if (n < 4)
    return;
  uniform_real_distribution<double> u(0, 1);
  auto pick = [&](int k) { return int(k * u(rng)); };
  VI x, cur = path, bounds, z(n), slot(nQ * 16, -1);
  vector<VI> before(nQ * 16), after(nQ * 16);
  auto edge = [&](int a, int b) {
    before[b].push_back(a);
    after[a].push_back(b);
  };
  for (int q = 0; q < nQ; q++) {
    int id = q * 16;
    edge(id, id + 15);
    for (int i = 0; i < int(Q[q].o.size()); i++) {
      edge(id, id + 1 + i);
      edge(id + 1 + i, id + 15);
      if (Q[q].o[i].src >= 0)
        edge(Q[q].o[i].src * 16 + 15, id + 1 + i);
    }
    for (auto &g : Q[q].pre)
      if (g.size() == 1 && g[0] >= 0)
        edge(g[0] * 16 + 15, id);
  }
  // Refresh these indices only after an accepted move. Keep the final
  // action fixed so removing a detour cannot also drop the last reward.
  auto refresh = [&]() {
    bounds.clear();
    for (int i = 0; i < n; i++) {
      z[i] = P[apt(cur[i])].z;
      if (i == 0 || z[i] != z[i - 1])
        bounds.push_back(i);
      if (cur[i] < nQ * 16)
        slot[cur[i]] = i;
    }
    bounds.push_back(n - 1);
  };
  refresh();
  double xpCost = goal.xpPenalty;
  auto price = [&](const Ev &v) {
    if (!v.missingXP)
      return goal(v);
    Ev partial = v;
    partial.T = v.elapsed;
    return goal(partial) + xpCost * v.missingXP;
  };
  double score = goal(e), best = score;
  VI group, mark(n, -1);
  for (int step = 0; step < rounds; step++) {
    double fraction = double(step) / rounds;
    // Allow a small temporary shortfall only inside the transfer search,
    // raising its cost as the search cools. The saved path must finish.
    if (goal.xpPenalty && step % max(1, rounds / 10) == 0) {
      xpCost = goal.xpPenalty *
               (fraction < 0.35 ? 1 : pow(2, 14 * (fraction - 0.35)));
      score = price(e);
    }
    const double temp = goal.heat * pow(focused     ? 0.01
                                        : transfers ? 0.02
                                                    : 0.003,
                                        fraction);
    int v = pick(bounds.size() - 1);
    // Leave half the draws unrestricted so work on the other side of
    // the crossing can move too. Bound retries even on a different map.
    if (focused && pick(4) < 2)
      for (int k = 0; k < 24 && !priorityZone(z[bounds[v]]); k++)
        v = pick(bounds.size() - 1);
    int a = bounds[v], b = bounds[v + 1], mode = pick(10);
    if (a >= b)
      continue;
    const int count = int(bounds.size()) - 1;
    if (mode < (transfers ? 7 : 6)) {
      int gap = -1;
      if (transfers) {
        // Choose a whole run of visits, then pull forward its prerequisites
        // or carry late work with it. Rank the cut and the new exit together.
        int end =
            mode < 3 ? v + 1 : min(v + 1 + int(u(rng) * u(rng) * 9), count);
        b = bounds[end];
        if (pick(6) == 0)
          a += pick(bounds[v + 1] - a);
        if (pick(6) == 0)
          b -= pick(b - bounds[end - 1]);
        if (a >= b)
          continue;

        if (mode < 3) {
          int dir = pick(2) ? 1 : -1;
          for (int w = v + dir; w >= 0 && w < count &&
                                abs(bounds[w] - a) < (focused ? 460 : 600);
               w += dir)
            if (z[bounds[w]] == z[bounds[v]]) {
              gap = bounds[w + pick(2)];
              if (focused && pick(2))
                gap = bounds[w] + pick(bounds[w + 1] - bounds[w] + 1);
              break;
            }
          if (gap >= a && gap <= b)
            continue;
        } else {
          auto edgeCost = [&](int i, int j) {
            int p = i < 0 ? homeP : apt(cur[i]), q = apt(cur[j]);
            return double(TA[1][p * size_t(nP) + q]) +
                   (P[p].z != P[q].z ? goal.crossing : 0);
          };
          double bestcost = 1e10;
          for (int sample = 0; sample < 6; sample++) {
            int j = max(0, min(count, v + pick(27) - 13));
            int d = bounds[j];
            if (d >= a && d <= b)
              continue;
            double cost = edgeCost(d - 1, a) + edgeCost(b - 1, d) -
                          edgeCost(d - 1, d) + 500 * u(rng);
            if (cost < bestcost) {
              gap = d;
              bestcost = cost;
            }
          }
        }
        if (gap < 0)
          continue;
      } else {
        if (mode < 4) {
          int dir = pick(2) ? 1 : -1;
          int j = v + dir;
          int skip = pick(3) == 0 ? 1 : 0;
          while (j >= 0 && j + 1 < int(bounds.size()) &&
                 abs(bounds[j] - a) < 750) {
            if (z[bounds[j]] == z[a] && skip-- == 0) {
              gap = pick(2) ? bounds[j] : bounds[j + 1];
              if (pick(3) == 0)
                gap = bounds[j] + pick(bounds[j + 1] - bounds[j] + 1);
              break;
            }
            j += dir;
          }
        } else {
          int j = v + pick(11) - 5;
          if (j >= 0 && j < int(bounds.size()))
            gap = bounds[j];
        }
        if (gap < 0 || (a <= gap && gap <= b))
          continue;
        if (pick(3) == 0) {
          if (pick(2))
            a += pick(b - a);
          else
            b -= pick(b - a);
        }
      }
      // Moving a visit earlier pulls in any missing mandatory pickups
      // and prerequisites. A delay also delays dependent actions. The
      // evaluator still checks alternatives, XP, slots and actual flights.
      group.clear();
      auto add = [&](int idx) {
        if (idx >= 0 && mark[idx] != step) {
          mark[idx] = step;
          group.push_back(idx);
        }
      };
      for (int i = a; i < b; i++)
        add(i);
      for (int i = 0; i < int(group.size()); i++) {
        int act = cur[group[i]];
        if (act >= nQ * 16)
          continue;
        if (gap < a) {
          for (int pre : before[act])
            if (slot[pre] >= gap)
              add(slot[pre]);
        } else {
          for (int post : after[act])
            if (slot[post] < gap)
              add(slot[post]);
        }
      }
      int lo = min(a, gap), hi = max(b, gap);
      x = cur;
      int p = lo;
      for (int phase = 0; phase < 2; phase++) {
        bool move = (gap < a) == (phase == 0);
        for (int i = lo; i < hi; i++)
          if ((mark[i] == step) == move)
            x[p++] = cur[i];
      }
    } else if (transfers) {
      // Swap two nearby groups of visits while retaining the actions
      // between them. The full replay rejects inverted dependencies.
      int j = min(count - 1, max(0, v + pick(13) - 6));
      if (j <= v)
        continue;
      int end = min(count, j + 1 + pick(3));
      int mid = min(j, v + 1 + pick(3));
      x = cur;
      int p = a;
      for (int i = bounds[j]; i < bounds[end]; i++)
        x[p++] = cur[i];
      for (int i = bounds[mid]; i < bounds[j]; i++)
        x[p++] = cur[i];
      for (int i = a; i < bounds[mid]; i++)
        x[p++] = cur[i];
    } else {
      if (mode == 6) {
        int j = v + 1 + pick(4);
        if (j + 1 >= int(bounds.size()))
          continue;
        a = bounds[v];
        b = bounds[j + 1];
      } else {
        if (b - a < 2)
          continue;
        a += pick(b - a - 1);
        b = a + 2 + pick(min(30, b - a - 1));
      }
      int m = mode == 6 ? bounds[v + 1] : a + 1 + pick(b - a - 1);
      x = cur;
      rotate(x.begin() + a, x.begin() + m, x.begin() + b);
    }
    if (x == cur)
      continue;
    if (focused && mode < 3 && b - a > 40)
      continue;
    Ev r = focused ? deferPickup(x, trial, goal.area)
                   : eval(x, trial, false, 1e18, transfers);
    const bool partial = goal.xpPenalty > 0 && r.why == 11 && r.missingXP > 0 &&
                         r.missingXP < 3000;
    if ((!partial && r.T >= 1e11) || r.fights > limit)
      continue;
    double value = price(r);
    if (value < score || u(rng) < exp((score - value) / temp)) {
      cur.swap(x);
      e = r;
      score = value;
      refresh();
      if (!partial && score < best - 0.01) {
        best = score;
        path = cur;
      }
    }
  }
}

// Optimize small windows between fixed endpoints. Price each directed gap
// including the exit. Approximate connections can only nominate proposals.
static void windows(VI &path, int limit, int rounds, mt19937 &rng,
                    const VisitScore &goal) {
  const int K = 11, n = path.size();
  if (n < K + 2)
    return;
  vector<float> dist((1 << K) * K);
  vector<int> prev((1 << K) * K), load(1 << K);
  Wk state, probe;
  auto ev = eval(path, state, true);
  double clock = goal(ev);
  for (int it = 0; it < rounds; it++) {
    int m = 7 + rng() % (K - 6);
    int off = rng() % (n - m);
    const int all = (1 << m) - 1;
    int mask[K] = {}, slots[K] = {}, p[K + 2];
    for (int i = 0; i < m; i++) {
      int a = path[off + i], q = a >> 4, k = a & 15;
      p[i] = apt(a);
      if (q >= nQ)
        continue;
      slots[i] = k == 0 ? 1 : k == 15 ? -1 : 0;
      for (int j = 0; j < m; j++)
        if (j != i) {
          int b = path[off + j], y = b >> 4, h = b & 15;
          if ((y == q && (h == 0 || k == 15)) ||
              (k > 0 && k < 15 && Q[q].o[k - 1].src == y && h == 15))
            mask[i] |= 1 << j;
          if (k == 0 && h == 15)
            for (const VI &g : Q[q].pre)
              if (g.size() == 1 && g[0] == y)
                mask[i] |= 1 << j;
        }
    }
    p[m] = off ? apt(path[off - 1]) : homeP;
    p[m + 1] = apt(path[off + m]);
    float gap[K + 2][K + 2];
    for (int i = 0; i <= m; i++)
      for (int j = 0; j <= m + 1; j++) {
        gap[i][j] = TA[state.lv[off] >= SPLV][p[i] * (size_t)nP + p[j]] +
                    (P[p[i]].z == P[p[j]].z ? 0 : goal.crossing);
      }
    auto cost = [&](int subset, int i) -> float & {
      return dist[subset * K + i];
    };
    fill_n(dist.begin(), (all + 1) * K, INF);
    load[0] = state.lg[off];
    // Subset DP tracks the cheapest arrival for every last action.
    // The active log size is independent of order inside the subset.
    for (int subset = 0; subset < all; subset++) {
      if (subset) {
        int h = __builtin_ctz(subset);
        load[subset] = load[subset ^ (1 << h)] + slots[h];
      }
      for (int bits = all ^ subset; bits; bits &= bits - 1) {
        int i = __builtin_ctz(bits);
        if ((mask[i] & ~subset) || load[subset] + slots[i] > CAP)
          continue;
        int next = subset | (1 << i);
        float value = INF;
        int last = -1;
        if (!subset)
          value = gap[m][i];
        for (int prevs = subset; prevs; prevs &= prevs - 1) {
          int j = __builtin_ctz(prevs);
          float c = cost(subset, j) + gap[j][i];
          if (c < value) {
            last = j;
            value = c;
          }
        }
        cost(next, i) = value;
        prev[next * K + i] = last;
      }
    }
    int last = -1;
    float best = INF;
    for (int j = 0; j < m; j++)
      if (cost(all, j) + gap[j][m + 1] < best) {
        last = j;
        best = cost(all, j) + gap[j][m + 1];
      }
    if (last < 0)
      continue;
    VI x = path;
    int subset = all;
    for (int j = m - 1; j >= 0; j--) {
      x[off + j] = path[off + last];
      int h = prev[subset * K + last];
      subset ^= 1 << last;
      last = h;
    }
    if (path == x)
      continue;
    auto r = eval(x, probe, true, clock);
    if (r.T > 1e11 || r.fights > limit || goal(r) + 0.05 >= clock)
      continue;
    path.swap(x);
    swap(state, probe);
    clock = goal(r);
  }
}

// A bind placed for the old visit order can be redundant or displaced.
// Try dropping it or binding at another nearby inn with full cooldowns.
static void bindSweep(VI &path, bool exchange = false) {
  Wk state;
  Ev start = eval(path, state, false);
  double best = start.T;
  for (int step = 0; step < 10; step++) {
    VI winner, base = path;
    double cost = best - 25;
    auto consider = [&](VI &t) {
      Ev test = eval(t, state, false, cost);
      if (test.T < cost) {
        winner = t;
        cost = test.T;
      }
    };
    int count = 0;
    double weak = 1e18;
    int remove = -1;
    for (int i = 0; i < int(base.size()); i++)
      if ((base[i] >> 4) >= nQ) {
        count++;
        VI t = base;
        t.erase(t.begin() + i);
        Ev e = eval(t, state, false, weak);
        if (e.T < weak) {
          remove = i;
          weak = e.T;
        }
        if (e.T < cost) {
          winner = t;
          cost = e.T;
        }
      }
    // At capacity the cheapest removal may lose time on its own.
    // Try replacing it before rejecting the pair.
    if (exchange && count == 20 && remove >= 0) {
      base.erase(base.begin() + remove);
      count--;
    }
    if (count < 20) {
      for (int i = 1; i < int(base.size()); i++) {
        if (exchange && ((base[i - 1] >> 4) >= nQ || (base[i] >> 4) >= nQ))
          continue;
        int a = apt(base[i - 1]), b = apt(base[i]);
        for (int k = 0; k < int(inns.size()); k++) {
          int inn = inns[k];
          if (P[a].z != P[inn].z && P[b].z != P[inn].z)
            continue;
          auto &w = TA[1];
          if (w[a * (size_t)nP + inn] + w[inn * (size_t)nP + b] >
              w[a * (size_t)nP + b] + 70)
            continue;
          VI t = base;
          t.insert(t.begin() + i, (nQ + k) * 16);
          consider(t);
        }
      }
    }
    if (winner.empty())
      break;
    path.swap(winner);
    best = cost;
  }
}

// The wrapper generates world and bounds.txt in an isolated build directory.
int main(int argc, char **argv) {
  if (argc < 4 || argc > 6)
    return 1;
  string refine;
  if (argc >= 5) {
    string name(argv[4]);
    if (name == "visits")
      pass = Pass::Visits;
    else if (name == "campaign")
      pass = Pass::Campaign;
    else if (name == "pace")
      pass = Pass::Pace;
    else if (name == "join" || name == "consolidate" || name == "explore" ||
             name == "windows" || name == "settle" || name == "transfers" ||
             name == "connections" || name == "approaches" ||
             name == "combine" || name == "opening") {
      refine = name;
      if (name != "join")
        CAP = 19;
    } else if (name != "initial")
      return 1;
  }
  if (argc == 6 && string(argv[5]) != "sequence")
    return 1;
  bool refinement = !refine.empty();
  TARGET = stoi(argv[1]);
  int iterations = stoi(argv[2]), seed = stoi(argv[3]);
  if (TARGET < 2 || TARGET > 60 || iterations < 0)
    return 1;
  ifstream in("world");
  string t;
  int n;
  vector<array<int, 2>> raw;
  struct Rq {
    int par, dis, unt, sta, ex;
    vector<int> src;
    vector<VI> g;
  };
  vector<Rq> rq;
  while (in >> t) {
    in.exceptions(ios::badbit | ios::failbit);
    if (t == "SPEED") {
      in >> SPD[0] >> SPD[1] >> SPLV >> GF;
    } else if (t == "NODES") {
      in >> n;
      for (int i = 0; i < n; i++) {
        int a, z, f;
        double x, y;
        string k;
        in >> a >> z >> x >> y >> k >> f;
        N.push_back({z, x, y, f});
      }
    } else if (t == "EDGES") {
      in >> n;
      for (int i = 0; i < n; i++) {
        Ed e;
        in >> e.a >> e.b >> e.c >> e.k;
        E.push_back(e);
      }
    } else if (t == "ZONES") {
      in >> n;
      for (int i = 0; i < n; i++) {
        int z;
        double x, y;
        in >> z >> x >> y;
        Z[z] = {x, y};
      }
    } else if (t == "INNS") {
      in >> n;
      for (int i = 0; i < n; i++) {
        int z;
        double x, y;
        in >> z >> x >> y;
        inns.push_back(pt(z, x, y));
      }
    } else if (t == "HOME") {
      int z;
      double x, y;
      in >> z >> x >> y;
      homeP = pt(z, x, y);
    } else if (t == "QUESTS") {
      in >> n;
      for (int i = 0; i < n; i++) {
        Qu q;
        Rq r;
        int gz, tz;
        double gx, gy, tx, ty;
        in >> q.id >> q.lvl >> q.ql >> q.minl >> q.maxl >> q.xp >> q.combat >>
            q.maxuse >> q.ts >> gz >> gx >> gy >> tz >> tx >> ty >> r.ex >>
            r.par >> r.dis >> r.unt >> r.sta;
        q.gp = pt(gz, gx, gy);
        q.tp = pt(tz, tx, ty);
        int m;
        in >> m;
        if (m < 0 || m > 8 || q.id <= 0)
          return 2;
        for (int j = 0; j < m; j++) {
          Ob o;
          int z;
          double x, y;
          in >> z >> x >> y >> o.fights >> o.secs >> o.lo >> o.hi >> o.npc >>
              o.item >> o.src;
          if (o.lo < 0 || o.hi < o.lo || o.hi >= 70)
            return 2;
          o.p = pt(z, x, y);
          r.src.push_back(o.src);
          q.o.push_back(o);
        }
        int g;
        in >> g;
        for (int j = 0; j < g; j++) {
          int l;
          in >> l;
          VI a(l);
          for (int &y : a)
            in >> y;
          r.g.push_back(a);
        }
        q.excl = r.ex;
        Q.push_back(q);
        rq.push_back(r);
        qi[q.id] = i;
      }
    } else if (t == "XPTABLE") {
      for (int l = 1; l < 60; l++)
        in >> XPN[l];
    } else if (t == "WALKS") {
      in >> n;
      for (int i = 0; i < n; i++) {
        int z;
        long a, b;
        double k;
        in >> z >> a >> b >> k;
        W[z][((u64)a << 32) | (unsigned)b] = k;
        hasW = true;
      }
    } else if (t == "ROUTE") {
      in >> n;
      for (int i = 0; i < n; i++) {
        int a, b;
        in >> a >> b;
        raw.push_back({a, b});
      }
    } else
      return 1;
    in.exceptions(ios::goodbit);
  }
  if (Q.empty() || N.empty() || raw.empty())
    return 2;
  for (auto e : E)
    if (e.a < 0 || e.b < 0 || e.a >= int(N.size()) || e.b >= int(N.size()))
      return 2;
  for (auto &z : W) {
    unordered_map<int, int> seen;
    for (auto &k : z.second) {
      int a = (int)(k.first >> 32);
      if (!seen.count(a)) {
        seen[a] = 1;
        ORG[z.first].push_back({a, (a / 10001) * Z[z.first].first / 10000,
                                (a % 10001) * Z[z.first].second / 10000});
      }
    }
  }
  nQ = Q.size();
  map<int, int> gm;
  gid.assign(nQ, -1);
  auto ix = [&](int id) {
    auto it = qi.find(id);
    return it == qi.end() ? -2 : it->second;
  };
  for (int i = 0; i < nQ; i++) {
    Qu &q = Q[i];
    Rq &r = rq[i];
    q.parent = r.par < 0 ? -1 : ix(r.par);
    q.dis = r.dis < 0 ? -1 : ix(r.dis);
    q.until = r.unt < 0 ? -1 : ix(r.unt);
    q.start = r.sta < 0 ? -1 : ix(r.sta);
    for (size_t j = 0; j < q.o.size(); j++)
      q.o[j].src = r.src[j] < 0 ? -1 : ix(r.src[j]);
    for (auto &g : r.g) {
      VI a;
      for (int y : g)
        a.push_back(ix(y));
      q.pre.push_back(a);
      for (int y : a)
        if (y >= 0)
          Q[y].kids.push_back(i);
    }
    if (r.ex >= 0) {
      if (!gm.count(r.ex))
        gm[r.ex] = nG++;
      gid[i] = gm[r.ex];
    }
    if (q.parent >= 0)
      Q[q.parent].kids.push_back(i);
    if (q.start >= 0)
      Q[q.start].kids.push_back(i);
    for (auto &o : q.o)
      if (o.src >= 0)
        Q[o.src].kids.push_back(i);
  }
  for (int i = 0; i < nQ; i++) {
    VI fr{i};
    vector<char> seen(nQ, 0);
    seen[i] = 1;
    for (int h = 0; h < 6 && !fr.empty(); h++) {
      VI nx;
      for (int x : fr)
        for (int k : Q[x].kids)
          if (!seen[k]) {
            seen[k] = 1;
            nx.push_back(k);
            Q[i].desc.push_back(k);
          }
      fr = nx;
    }
  }
  shoff.assign(nQ, 0);
  for (int i = 0; i < nQ; i++) {
    shoff[i] = nSh;
    nSh += Q[i].o.size();
    if (Q[i].o.size() > 14)
      fprintf(stderr, "quest %d has too many objectives\n", Q[i].id);
  }
  map<int, vector<pair<int, int>>> npc;
  for (int i = 0; i < nQ; i++)
    for (size_t j = 0; j < Q[i].o.size(); j++)
      if (Q[i].o[j].npc > 0 && Q[i].o[j].fights > 0)
        npc[Q[i].o[j].npc].push_back({i, (int)j});
  for (auto &k : npc)
    for (auto &a : k.second)
      for (auto &b : k.second)
        if (a != b) {
          Ob &o = Q[a.first].o[a.second], &p = Q[b.first].o[b.second];
          if (o.item <= 0 || o.item != p.item)
            o.share.push_back(b);
        }
  for (auto &x : N)
    if (x.fl)
      fnP.push_back(pt(x.z, x.x, x.y));
  for (int L = 1; L < 64; L++)
    for (int m = 0; m < 70; m++)
      KX[L][m] = killxp(L, m);
  prep();

  deadline.assign(nQ * 16, 60);
  ifstream limits("bounds.txt");
  int rqid, rstep, rlevel;
  while (limits >> rqid >> rstep >> rlevel) {
    int i = ix(rqid);
    if (i < 0 || rstep < 0 || rstep >= 9)
      return 2;
    auto &q = Q[i];
    int bound = q.maxuse;
    if (q.xp <= 100) {
      bound = 0;
      while (bound < 10 && q.xp > min(100.0, XPN[bound + 1] * 0.01))
        bound++;
    }
    deadline[i * 16 + rstep] = max(bound, rlevel);
  }
  // A saved order may already have used the wider budget.
  if (refine == "join") {
    int open = 0;
    for (auto [id, k] : raw) {
      if (id != 0)
        open += (k == 0) - (k == 9);
      CAP = min(19, max(CAP, open));
    }
  }
  VI R;
  vector<bool> paid(nQ, false);
  for (auto [id, k] : raw) {
    if (id == 0 && refinement && k < 0 && k >= -int(inns.size())) {
      R.push_back((nQ - k - 1) * 16);
      continue;
    }
    int i = ix(id);
    if (i < 0 || k < 0 || (k != 9 && k > int(Q[i].o.size())))
      return 2;
    if (k == 9)
      paid[i] = true;
    R.push_back(i * 16 + (k == 9 ? 15 : k));
  }
  Wk w, w2;
  Ev e = eval(R, w, true);
  if (e.T >= 1e11)
    return 3;
  int maxFights = e.fights;
  for (size_t i = 0; i < R.size(); i++) {
    if ((R[i] >> 4) < nQ && (R[i] & 15) == 0 && triv(Q[R[i] >> 4], w.lv[i]))
      Q[R[i] >> 4].exempt = w.lv[i];
  }
  NT = true;
  mt19937 r(seed);
  uniform_real_distribution<double> U(0, 1);
  VI B = R, C = R, inR(nQ, 0);
  double bT = e.T, cT = e.T;
  int maxRuin = pass == Pass::Pace ? 9 : limitedInsertion() ? 11 : 22;
  const double heat = pass == Pass::Pace ? 90 : limitedInsertion() ? 100 : 400;
  for (int iteration = 0; !refinement && iteration < iterations; iteration++) {
    if (limitedInsertion() && iteration > 0 && iteration % 9000 == 0) {
      polish(B, maxFights, 36000, r);
      C = B;
      bT = cT = eval(B, w, true).T;
    }
    double temp = heat * pow(0.01, double(iteration) / iterations);
    VI S = C;
    w2.lv = w.lv;
    w2.lg = w.lg;
    w2.lv.resize(S.size() + 1, w.lv.empty() ? 1 : w.lv.back());
    w2.lg.resize(S.size() + 1, 0);
    fill(inR.begin(), inR.end(), 0);
    for (int a : S)
      if ((a >> 4) < nQ)
        inR[a >> 4] = 1;
    // ---- ruin: quests near a random action in time and space, or a random
    // window
    int m = S.size();
    if (m < 3)
      break;
    vector<uint8_t> rem(nQ, 0);
    VI rl;
    int want = 1 + (int)(U(r) * U(r) * maxRuin);
    double mode = U(r);
    // Never recreate an unfinished quest as a paid one.
    auto add = [&](int q) {
      if (q < nQ && paid[q] && inR[q] && !rem[q]) {
        rem[q] = 1;
        rl.push_back(q);
      }
    };
    int c0 = int(U(r) * m);
    if (mode < 0.4) {
      int len = 5 + (int)(U(r) * 60);
      for (int i = c0; i < min(m, c0 + len) && (int)rl.size() < want; i++)
        if (U(r) < 0.7)
          add(S[i] >> 4);
    } else if (mode < 0.8) {
      int p = apt(S[c0]);
      vector<pair<float, int>> d;
      for (int i = 0; i < m; i++) {
        if ((S[i] >> 4) >= nQ)
          continue;
        float x = TA[1][p * (size_t)nP + apt(S[i])];
        if (x < 500)
          d.push_back({x * (float)(0.5 + U(r)), S[i] >> 4});
      }
      sort(d.begin(), d.end());
      for (auto &x : d) {
        if ((int)rl.size() >= want)
          break;
        add(x.second);
      }
    } else if (mode < 0.9) {
      for (int i = 0; i < want; i++)
        add(S[(int)(U(r) * m)] >> 4);
    } // scattered
    else {
      int z = P[apt(S[c0])].z;
      for (int i = max(0, c0 - 80);
           i < min(m, c0 + 80) && (int)rl.size() < want * 2; i++)
        if ((S[i] >> 4) < nQ && P[apt(S[i])].z == z)
          add(S[i] >> 4);
    }
    // dependants whose prerequisites vanish
    for (size_t i = 0; i < rl.size(); i++)
      for (int k : Q[rl[i]].kids)
        if (inR[k] && !rem[k]) {
          bool ok = true;
          for (auto &g : Q[k].pre) {
            bool o = false;
            for (int x : g)
              if (x >= 0 && inR[x] && !rem[x]) {
                o = true;
                break;
              }
            if (!o)
              ok = false;
          }
          if (Q[k].parent >= 0 && rem[Q[k].parent])
            ok = false;
          if (Q[k].start >= 0 && rem[Q[k].start])
            ok = false;
          for (auto &o : Q[k].o)
            if (o.src >= 0 && rem[o.src])
              ok = false;
          if (!ok)
            add(k);
        }
    // rebuild arrays without removed quests
    {
      VI X;
      vector<int> lv, lg;
      int open = 0;
      vector<uint8_t> op(nQ, 0);
      for (int i = 0; i < m; i++) {
        int q = S[i] >> 4;
        if (q < nQ && rem[q]) {
          if ((S[i] & 15) == 0) {
            open++;
            op[q] = 1;
          }
          if ((S[i] & 15) == 15 && op[q])
            open--;
          continue;
        }
        X.push_back(S[i]);
        lv.push_back(w2.lv[i]);
        lg.push_back(max(0, w2.lg[i] - open));
      }
      lv.push_back(w2.lv[m]);
      lg.push_back(max(0, w2.lg[m] - open));
      S.swap(X);
      w2.lv.swap(lv);
      w2.lg.swap(lg);
    }
    for (int q : rl)
      inR[q] = 0;
    // Reinsert only the removed chains. Rotate the ordering rule.
    VI cand = rl;
    double so = U(r);
    if (so < 0.35)
      shuffle(cand.begin(), cand.end(), r);
    else if (so < 0.7)
      sort(cand.begin(), cand.end(), [&](int a, int b) {
        return Q[a].minl < Q[b].minl || (Q[a].minl == Q[b].minl && a < b);
      });
    else
      sort(cand.begin(), cand.end(), [&](int a, int b) {
        return estXp(a, Q[a].ql) / estWork(a) > estXp(b, Q[b].ql) / estWork(b);
      });
    vector<int> tpos(nQ, -1);
    auto idx = [&] {
      fill(tpos.begin(), tpos.end(), -1);
      for (int i = 0; i < (int)S.size(); i++)
        if ((S[i] >> 4) < nQ && (S[i] & 15) == 15)
          tpos[S[i] >> 4] = i;
    };
    idx();
    VI left;
    for (int pass = 0; pass < 3; pass++) {
      left.clear();
      bool any = false;
      for (int q : cand) {
        if (inR[q])
          continue;
        Qu &u = Q[q];
        int lo = 0;
        bool ok = true;
        for (auto &g : u.pre) {
          int b = 1 << 30;
          for (int x : g)
            if (x >= 0 && tpos[x] >= 0)
              b = min(b, tpos[x] + 1);
          if (b == (1 << 30)) {
            ok = false;
            break;
          }
          lo = max(lo, b);
        }
        for (auto &o : u.o)
          if (o.src != -1) {
            if (o.src < 0 || tpos[o.src] < 0)
              ok = false;
            else
              lo = max(lo, tpos[o.src] + 1);
          }
        if (gid[q] >= 0)
          for (int a : S)
            if ((a >> 4) < nQ && gid[a >> 4] == gid[q]) {
              ok = false;
              break;
            }
        if (!ok) {
          left.push_back(q);
          continue;
        }
        if (u.parent >= 0 ||
            u.start >= 0) { // only inside the parent's open window
          left.push_back(q);
          continue;
        }
        Ins b = best(S, w2, q, lo, r);
        if (b.d > 1e17) {
          left.push_back(q);
          continue;
        }
        apply(S, w2, q, b);
        inR[q] = 1;
        any = true;
        idx();
      }
      cand = left;
      if (!any || cand.empty())
        break;
    }
    if (!left.empty() || S.size() != R.size())
      continue;
    Ev x = eval(S, w2, true, cT + 20 * temp + 20000);

    if (x.fights > maxFights || x.T >= 1e11)
      continue;
    if (x.T < cT || U(r) < exp((cT - x.T) / temp)) {
      C = S;
      cT = x.T;
      swap(w, w2);
      if (cT < bT - 1e-6) {
        bT = cT;
        B = C;
      }
    }
  }
  auto writeOrder = [](const VI &order, string name) {
    ofstream out(name);
    out.exceptions(ios::badbit | ios::failbit);
    // A repeated bind to the same home is a detour with no state change.
    // Never encode one as a way to run down the cooldown.
    int lastInn = -1;
    for (int a : order) {
      int q = a >> 4, k = a & 15;
      if (q >= nQ) {
        if (q == lastInn)
          continue;
        lastInn = q;
        out << 0 << " " << -(q - nQ) - 1 << "\n";
      } else
        out << Q[q].id << " " << (k == 15 ? 9 : k) << "\n";
    }
  };
  if (refinement) {
    // First join visits within the old slot budget. Widen the budget
    // before trying larger moves. Cool down and revisit inn locations
    // only after changing the order of quest work.
    if (refine == "join")
      visits(B, maxFights, iterations, r, {36, 1250, 0.8});
    if (refine == "consolidate")
      visits(B, maxFights, iterations, r, {42, 1230, 0.75});
    if (refine == "explore")
      visits(B, maxFights, iterations, r, {85, 1100, 0.5});
    if (refine == "windows")
      windows(B, maxFights, iterations, r, {0, 520, 0.6});
    if (refine == "settle") {
      VisitScore goal{12, 860, 0.5};
      visits(B, maxFights, iterations, r, goal);
      windows(B, maxFights, 16000, r, goal);
      if (argc == 5)
        bindSweep(B);
    }
    if (refine == "transfers" || refine == "connections" ||
        refine == "approaches" || refine == "combine" || refine == "opening") {
      const bool first = refine == "transfers";
      VisitScore goal = first ? VisitScore{100, 675, 0.5, 0.7, 0.25, 1.2}
                              : VisitScore{45, 730, 0.65, 0.4, 0.2};
      if (refine == "approaches")
        goal = {90, 730, 0.6, 0.65, 0.35, 0.65, {0.5, 800}};
      if (refine == "combine")
        goal = {52, 540, 0.45, 0.35, 0.23, 0, {0.15, 450}};
      if (refine == "opening")
        goal = {80, 650, 1.5, 0.4, 0.23, 0.8, {0.3, 600}};
      visits(B, maxFights, iterations, r, goal);
      windows(B, maxFights, first ? 8000 : 16000, r, {0, 600, 0.6});
      if (!first && argc == 5)
        bindSweep(B, true);
    }
    writeOrder(B, "sequence");
    return 0;
  }
  if (pass != Pass::Initial)
    polish(B, maxFights, pass == Pass::Visits ? 60000 : 160000, r);
  writeOrder(B, "sequence");
  if (argc == 6)
    return 0;
  R = B;
  e = eval(R, w, true);
  // Compare a bind with its full downstream cooldown and approach cost.
  double T = e.T;
  int nb = 0;
  while (nb < (pass == Pass::Pace ? 20 : 32)) {
    double bt = T - 15;
    VI bs;
    string d;
    int n = R.size();
    for (int i = 1; i < n; i++) {
      for (size_t k = 0; k < inns.size(); k++) {
        float a = TA[1][apt(R[i - 1]) * (size_t)nP + inns[k]],
              b = TA[1][inns[k] * (size_t)nP + apt(R[i])],
              c = TA[1][apt(R[i - 1]) * (size_t)nP + apt(R[i])];
        if (a + b - c > 90)
          continue;
        VI X = R;
        X.insert(X.begin() + i, (int)(nQ + k) * 16);
        Wk wx;
        Ev y = eval(X, wx, false);
        if (y.T < bt) {
          bt = y.T;
          bs = X;
          d = "level " + to_string(w.lv[min(i, (int)w.lv.size() - 1)]) +
              " zone " + to_string(P[inns[k]].z);
        }
      }
    }
    if (bs.empty())
      break;
    printf("  bind %d at %s saves %.0f s\n", ++nb, d.c_str(), T - bt);
    R = bs;
    T = bt;
    e = eval(R, w, true);
  }

  writeOrder(R, "with_inns");
  return 0;
}
