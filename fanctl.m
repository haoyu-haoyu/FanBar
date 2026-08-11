// fanctl — sensor-driven fan controller for Apple Silicon Macs
//
// Build:   clang -O2 -Wall -Wextra -fobjc-arc -framework IOKit -framework Foundation -o fanctl fanctl.m
// Usage:   fanctl status              (no root)
//          sudo fanctl run            (daemon; normally launched by launchd)
//          sudo fanctl set <rpm>      (pin every fan)
//          sudo fanctl precool <dur>  (hold a floor for a while, e.g. 15m)
//          sudo fanctl standby <dur>  (stand down until the deadline; the inverse)
//          sudo fanctl calibrate      (find this machine's sensor keys by measurement)
//          sudo fanctl auto           (hand control back to macOS)
//
// The SMC interface is undocumented and reverse-engineered. Everything here is
// verified against AppleSMCKeysEndpoint on arm64; Intel Macs use different key
// types ('fpe2' rather than 'flt ') and a different service name.
//
// Design invariants, in order of importance:
//   1. Every exit path returns the fans to macOS control. A stuck fan is the
//      worst outcome this program can produce, so release_all() guards each one.
//   2. Duty 0 means "release", not "minimum RPM". macOS can idle these fans at
//      0 rpm and we cannot, so at the bottom of the curve we must step aside
//      rather than impose a 1200 rpm floor the stock controller never uses.
//   3. Hysteresis state is driven by the curve alone. Any external floor
//      (precool) applies to the output only, or the release condition rots.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <sys/sysctl.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/IOKitLib.h>
#include <signal.h>
#include <unistd.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include <errno.h>
#include <math.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <signal.h>
#include <libproc.h>
#include <sys/param.h>
#include <pthread.h>

// ---------------------------------------------------------------- SMC layer

#define KERNEL_INDEX_SMC     2
#define SMC_CMD_READ_BYTES   5
#define SMC_CMD_WRITE_BYTES  6
#define SMC_CMD_READ_INDEX   8
#define SMC_CMD_READ_KEYINFO 9

typedef struct { char major, minor, build, reserved; uint16_t release; } vers_t;
typedef struct { uint16_t version, length; uint32_t cpuPLimit, gpuPLimit, memPLimit; } plimit_t;
typedef struct { uint32_t dataSize, dataType; uint8_t dataAttributes; } keyinfo_t;

typedef struct {
    uint32_t  key;
    vers_t    vers;
    plimit_t  pLimitData;
    keyinfo_t keyInfo;
    uint8_t   result, status, data8;
    uint32_t  data32;
    uint8_t   bytes[32];
} SMCParam;

_Static_assert(sizeof(SMCParam) == 80, "SMCParam must be 80 bytes");

static io_connect_t g_conn = 0;

static uint32_t s2k(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8)  | (uint32_t)(uint8_t)s[3];
}
static void k2s(uint32_t k, char *out) {
    out[0] = k >> 24; out[1] = k >> 16; out[2] = k >> 8; out[3] = k; out[4] = 0;
}

static int smc_open(void) {
    // Apple Silicon publishes AppleSMCKeysEndpoint; Intel publishes AppleSMC.
    static const char *names[] = { "AppleSMCKeysEndpoint", "AppleSMC" };
    for (int i = 0; i < 2; i++) {
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                      IOServiceMatching(names[i]));
        if (!svc) continue;
        kern_return_t r = IOServiceOpen(svc, mach_task_self(), 0, &g_conn);
        IOObjectRelease(svc);
        if (r == kIOReturnSuccess) return 0;
    }
    return -1;
}

static kern_return_t smc_call(SMCParam *in, SMCParam *out) {
    size_t osz = sizeof(SMCParam);
    return IOConnectCallStructMethod(g_conn, KERNEL_INDEX_SMC, in, sizeof(*in), out, &osz);
}

static int smc_keyinfo(uint32_t key, keyinfo_t *ki) {
    SMCParam in = {0}, out = {0};
    in.key = key;
    in.data8 = SMC_CMD_READ_KEYINFO;
    if (smc_call(&in, &out) != kIOReturnSuccess || out.result) return -1;
    *ki = out.keyInfo;
    return 0;
}

static int smc_read_raw(uint32_t key, keyinfo_t *ki, uint8_t *buf) {
    if (smc_keyinfo(key, ki) != 0) return -1;
    if (ki->dataSize == 0 || ki->dataSize > 32) return -1;
    SMCParam in = {0}, out = {0};
    in.key = key;
    in.keyInfo.dataSize = ki->dataSize;
    in.data8 = SMC_CMD_READ_BYTES;
    if (smc_call(&in, &out) != kIOReturnSuccess || out.result) return -1;
    memcpy(buf, out.bytes, ki->dataSize);
    return 0;
}

// Fan RPM and temperatures are 'flt' (native-endian IEEE 754) on Apple Silicon.
static int smc_read_flt(const char *key, float *out) {
    keyinfo_t ki; uint8_t buf[32];
    if (smc_read_raw(s2k(key), &ki, buf) != 0) return -1;
    char t[5]; k2s(ki.dataType, t);
    if (strcmp(t, "flt ") != 0 || ki.dataSize != 4) return -1;
    memcpy(out, buf, 4);
    return 0;
}

static int smc_read_u8(const char *key, uint8_t *out) {
    keyinfo_t ki; uint8_t buf[32];
    if (smc_read_raw(s2k(key), &ki, buf) != 0) return -1;
    if (ki.dataSize != 1) return -1;
    *out = buf[0];
    return 0;
}

// Returns 0 ok, -1 IOKit/argument failure, -2 SMC rejected (typically: not root).
// Callers must have verified the key's declared size and type beforehand; see
// fan_probe_keys(). Writing a wrong-width value to an undocumented register is
// not something to discover at runtime.
static uint8_t g_last_smc_result = 0;   // raw result byte of the last write

static int smc_write(const char *key, uint32_t size, const void *buf) {
    SMCParam in = {0}, out = {0};
    g_last_smc_result = 0;
    if (size == 0 || size > sizeof in.bytes) return -1;
    in.key = s2k(key);
    in.data8 = SMC_CMD_WRITE_BYTES;
    in.keyInfo.dataSize = size;
    memcpy(in.bytes, buf, size);
    if (smc_call(&in, &out) != kIOReturnSuccess) return -1;
    g_last_smc_result = out.result;
    // Observed: 0x82 = firmware rejects (fan held in system mode 3),
    // 0x86 = key is not writable. Callers report g_last_smc_result.
    return out.result ? -2 : 0;
}

static int smc_write_flt(const char *key, float v) { return smc_write(key, 4, &v); }
static int smc_write_u8(const char *key, uint8_t v) { return smc_write(key, 1, &v); }

// Confirms a key exists with exactly the size and type we intend to write.
static int smc_check_key(const char *key, const char *want_type, uint32_t want_size) {
    keyinfo_t ki;
    if (smc_keyinfo(s2k(key), &ki) != 0) return -1;
    char t[5]; k2s(ki.dataType, t);
    if (ki.dataSize != want_size || strcmp(t, want_type) != 0) return -1;
    return 0;
}

// ------------------------------------------------------------------- config

#define MAX_FANS    8
#define MAX_SENSORS 256
#define MAX_CURVE   16

#define POLL_MS_MIN   200
#define POLL_MS_MAX 60000

typedef struct { double t, pct; } curve_pt;

/// What a fan is being asked to do.
enum { FAN_CURVE = 0, FAN_CONSTANT, FAN_OFF };

/// Everything that can differ BETWEEN fans.
///
/// It used to be one global curve driving every fan through its own rpm range.
/// That is right on this machine — two fans, one heatsink assembly — and wrong
/// on any Mac whose fans sit in different places, which is why every comparable
/// tool binds each fan separately. The sensor list is per-fan for the same
/// reason: "drive the exhaust fan from the GPU" is the thing people actually
/// want and could not previously be expressed at all.
typedef struct {
    int      mode;              // FAN_CURVE / FAN_CONSTANT / FAN_OFF
    double   rpm;               // FAN_CONSTANT only
    double   force_max_above_c; // ignore the curve and go to 100% above this
    double   min_duty_pct;      // never command less than stock once armed
    curve_pt curve[MAX_CURVE];
    int      ncurve;
    // Optional second curve used on battery. A fan draws power and is more
    // socially awkward away from a desk, so the right trade differs from the
    // one made on mains. Empty means "use the same curve".
    curve_pt curve_batt[MAX_CURVE];
    int      ncurve_batt;
    char     prefixes[8][8];
    int      nprefix;
} fanconf_t;

typedef struct {
    int      poll_ms;
    double   ema_alpha_up;      // smoothing when the hot spot is rising
    double   ema_alpha_down;    // smoothing when falling (slower = less hunting)
    double   ramp_rpm_per_s;
    double   hysteresis_c;
    double   precool_pct;
    /// Per-fan settings. `nfan == 1` means "this one applies to every fan",
    /// which is what a config written before "fans" existed decodes to — so an
    /// old file keeps behaving exactly as it did.
    fanconf_t fan[MAX_FANS];
    int      nfan;
    /// Whether "fans" was actually present. `nfan == 1` alone cannot say: a
    /// one-entry array parses identically to a config with no array at all, so
    /// the ambiguity warning could never fire on the single most likely
    /// hand-edit — one entry, meant for one fan, quietly applied to both.
    int      fans_explicit;
} config_t;

/// The settings for fan `i`, honouring the one-config-for-all shorthand.
static const fanconf_t *fan_conf(const config_t *c, int i) {
    return &c->fan[(c->nfan == 1 || i >= c->nfan) ? 0 : i];
}

static void config_defaults(config_t *c) {
    memset(c, 0, sizeof *c);
    c->nfan = 1;                 // one setting, applied to every fan
    fanconf_t *f = &c->fan[0];
    f->mode = FAN_CURVE;
    c->poll_ms         = 2000;
    c->ema_alpha_up    = 0.25;
    c->ema_alpha_down  = 0.05;
    c->ramp_rpm_per_s  = 300;
    c->hysteresis_c    = 4.0;
    // Above this, ignore the curve and command maximum. The earlier design handed
    // control back to macOS here; that was backwards. Measured on this machine,
    // stock holds ~2300 rpm at 94-96C -- Apple protects the SoC by throttling,
    // not by airflow, and throttling happens regardless of fan mode. Releasing at
    // the hottest moment would therefore have cut the fans from ~5400 to ~2300
    // rpm. Forcing maximum is also correct whether a manual target behaves as a
    // floor or as a hard cap, which removes that open question from the hot path.
    f->force_max_above_c = 96.0;
    // Once we take the fans off macOS we must never command LESS airflow than it
    // would have. Measured across a full load ramp, stock holds ~2310 rpm on fan0
    // (24.2% of its 1200-5779 range) and ~2500 rpm on fan1 (25.8% of 1200-6241)
    // FLAT from 65C to 107C. fan1's figure is idle-band only, so 30% is used
    // rather than the 27% that would just clear it. Without this floor the band just
    // above the curve's 0% foot commands as little as 1200 rpm in manual mode,
    // where macOS cannot compensate -- arming would make the machine hotter than
    // not installing this at all. Kept out of the curve deliberately: a
    // hand-edited curve is exactly how this defect would come back.
    f->min_duty_pct    = 30.0;
    c->precool_pct     = 70.0;
    // Cooling-first profile. Stock was measured holding 2300 rpm at 94C and
    // 3105 rpm at 95.3C -- Apple lets this SoC sit in the mid-90s rather than
    // spin the fans, trading temperature for silence. This inverts that trade.
    // The foot MUST stay at 0%: curve_pct() returns the first point's value for
    // anything below it, so a non-zero foot would command ~2350 rpm while the
    // machine idles at 66C -- pure noise, since nothing is throttling there --
    // and would also disable the duty<=0 release path, which is a fail-safe.
    // With ema smoothing an idle max-die of 64-74C settles near 69C, below the
    // 72C foot, so a genuinely idle machine still stops both fans. Everything
    // above ramps hard. For a quieter profile, raise the foot and flatten 78-84.
    f->ncurve = 5;
    f->curve[0] = (curve_pt){72,   0};
    f->curve[1] = (curve_pt){78,  40};
    f->curve[2] = (curve_pt){84,  70};
    f->curve[3] = (curve_pt){90,  90};
    f->curve[4] = (curve_pt){94, 100};
    f->ncurve_batt = 0;
    // "Tp" and "Tg", not "Tp0" and "Tg0". The third character is not a family
    // marker, it is part of an arbitrary key: this M1 Pro happens to put every
    // die sensor under Tp0*/Tg0*, but the M5 GPU keys published by exelban/stats
    // include Tg1Y, Tg1c and Tg1g — half its GPU sensors sit outside Tg0*. A
    // default that quietly reads half the GPU is worse than one that reads none,
    // because nothing on screen would say so.
    //
    // Widening costs nothing here: hot_temp takes the MAX over matched sensors,
    // every read is range-checked, and on this machine Tp1*/Tg1* do not exist,
    // so the matched set is byte-for-byte what it was.
    f->nprefix = 2;
    strcpy(f->prefixes[0], "Tp");
    strcpy(f->prefixes[1], "Tg");

    // Every slot is a valid config, not just the ones "fans" happens to fill:
    // an entry that fails to parse then degrades to the default rather than to
    // a zero curve, which reads as "release the fan" and would be silent.
    for (int i = 1; i < MAX_FANS; i++) c->fan[i] = *f;
    c->nfan = 1;
}

// Counts values config_load rejected. The daemon tolerates them and falls back
// to defaults; `apply` must not, or a user edits their curve, sees "applied",
// and silently keeps the old behaviour.
static int g_config_rejects = 0;

static void parse_curve(id cv, curve_pt *dst, int *ndst, const char *name);

static int num_in_range(id v, double lo, double hi, double *out) {
    if (![v isKindOfClass:[NSNumber class]]) return 0;
    double d = [v doubleValue];
    if (!isfinite(d) || d < lo || d > hi) return 0;
    *out = d;
    return 1;
}

// Same, but names the key when it rejects, so a typo is visible rather than
// silently falling back to the default.
static void num_or_warn(NSDictionary *d, NSString *key, double lo, double hi, double *dst) {
    id v = d[key];
    if (!v) return;
    double got;
    if (num_in_range(v, lo, hi, &got)) *dst = got;
    else {
        g_config_rejects++;
        fprintf(stderr, "config: ignoring \"%s\" (want a number in %g..%g)\n",
                key.UTF8String, lo, hi);
    }
}

// Returns 0 if the file was read, -1 if defaults were kept. Individual bad
// values are rejected one by one so a typo degrades rather than producing a
// nonsense curve — but a malformed curve is rejected wholesale, because a
// partially applied curve is worse than the default one.
/// Rejects keys that look honoured but are not — the same trap R10 removed for
/// out-of-range values. Applied to "fans" entries too: a typo one level down is
/// exactly as silent as a typo at the top, and harder to spot.
static void warn_unknown_keys(NSDictionary *d, const char *label) {
    // Split deliberately: a "fans" entry that sets poll_ms is NOT honoured, so
    // accepting the key there would be the same silent-drop trap one level down.
    static NSArray *perfan = nil, *global = nil;
    if (!perfan) {
        perfan = @[@"sensors", @"curve", @"curve_battery", @"force_max_above_c",
                   @"min_duty_pct", @"mode", @"rpm", @"name"];
        global = @[@"poll_ms", @"ema_alpha_up", @"ema_alpha_down", @"ramp_rpm_per_s",
                   @"hysteresis_c", @"precool_pct", @"fans"];
    }
    int top = (label[0] == 0);
    for (id k in d) {
        if (![k isKindOfClass:[NSString class]]) continue;
        NSString *key = k;
        if ([key hasPrefix:@"_"] || [perfan containsObject:key]) continue;
        if (top && [global containsObject:key]) continue;
        if ([key isEqualToString:@"release_above_c"])
            fprintf(stderr, "config: \"release_above_c\" is gone — it became "
                            "\"force_max_above_c\", and the meaning is INVERTED "
                            "(command 100%%, not hand back to macOS)\n");
        else {
            g_config_rejects++;
            fprintf(stderr, "config: ignoring unknown key \"%s%s\"\n",
                    label, key.UTF8String);
        }
    }
}

/// Reads one fan's settings out of a dictionary. Used for the top level (where
/// it produces fan[0]) and for each entry of "fans".
/// Returns how many settings it actually applied, so the caller can tell a
/// "fans" entry that changes behaviour from one carrying only a `name` —
/// which the daemon does not parse at all. Counting beats comparing the
/// struct: `fanconf_t` holds a partially-filled `curve[MAX_CURVE]` plus
/// padding, so a memcmp is only correct by accident of how it was copied.
static int parse_fan(NSDictionary *d, fanconf_t *f, const char *label) {
    int applied = 0;
    num_or_warn(d, @"force_max_above_c", 85, 120, &f->force_max_above_c);
    num_or_warn(d, @"min_duty_pct",      0,  100, &f->min_duty_pct);

    id mv = d[@"mode"];
    if (mv) {
        NSString *m = [mv isKindOfClass:[NSString class]] ? mv : nil;
        if ([m isEqualToString:@"constant"]) f->mode = FAN_CONSTANT;
        else if ([m isEqualToString:@"off"] || [m isEqualToString:@"auto"]) f->mode = FAN_OFF;
        else if ([m isEqualToString:@"curve"]) f->mode = FAN_CURVE;
        else {
            // It used to say "using curve" and then not set anything, so an
            // inherited "constant" survived a typo and pinned the fan. Refused
            // now, like every other out-of-range value.
            g_config_rejects++;
            fprintf(stderr, "config: %smode must be \"curve\", \"constant\" or "
                            "\"off\"\n", label);
        }
    }
    // Bounded by the fan's own range at command time; this only rejects values
    // that cannot be a speed at all.
    num_or_warn(d, @"rpm", 0, 20000, &f->rpm);

    id sv = d[@"sensors"];
    if (sv) {
        NSArray *sens = [sv isKindOfClass:[NSArray class]] ? sv : nil;
        int k = 0, bad = 0;
        for (id s in sens) {
            // Every one of these used to be a silent `continue`. A dropped entry
            // is a sensor family the daemon will never read, which is exactly
            // the "looks honoured but is not" case apply exists to refuse.
            if (k >= 8) { bad++; continue; }
            NSString *p = [s isKindOfClass:[NSString class]]
                        ? [s stringByReplacingOccurrencesOfString:@"*" withString:@""] : nil;
            const char *cs = p.UTF8String;
            if (!cs || strlen(cs) == 0 || strlen(cs) > 7) { bad++; continue; }
            strlcpy(f->prefixes[k], cs, sizeof f->prefixes[k]);
            k++;
        }
        if (!sens || sens.count == 0 || bad > 0 || k == 0) {
            g_config_rejects++;
            fprintf(stderr, "config: bad \"%ssensors\" (need 1-8 non-empty prefixes "
                            "of at most 7 characters)\n", label);
        }
        if (k > 0) f->nprefix = k;
    }

    char buf[32];
    snprintf(buf, sizeof buf, "%scurve", label);
    parse_curve(d[@"curve"], f->curve, &f->ncurve, buf);
    snprintf(buf, sizeof buf, "%scurve_battery", label);
    parse_curve(d[@"curve_battery"], f->curve_batt, &f->ncurve_batt, buf);

    for (NSString *k in @[@"force_max_above_c", @"min_duty_pct", @"mode", @"rpm",
                          @"sensors", @"curve", @"curve_battery"])
        if (d[k]) applied++;
    return applied;
}

static int config_load(config_t *c, const char *path) {
    NSError *err = nil;
    NSData *data = [NSData dataWithContentsOfFile:@(path) options:0 error:&err];
    if (!data) return -1;

    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![root isKindOfClass:[NSDictionary class]]) {
        fprintf(stderr, "config: %s is not a JSON object, using defaults\n", path);
        return -1;
    }
    NSDictionary *d = root;

    double poll = c->poll_ms;
    num_or_warn(d, @"poll_ms",         POLL_MS_MIN, POLL_MS_MAX, &poll);
    c->poll_ms = (int)poll;
    num_or_warn(d, @"ema_alpha_up",    0.001, 1.0,    &c->ema_alpha_up);
    num_or_warn(d, @"ema_alpha_down",  0.001, 1.0,    &c->ema_alpha_down);
    num_or_warn(d, @"ramp_rpm_per_s",  1,     100000, &c->ramp_rpm_per_s);
    num_or_warn(d, @"hysteresis_c",    0,     50,     &c->hysteresis_c);
    num_or_warn(d, @"precool_pct",     0,     100,    &c->precool_pct);

    // The top level still carries one fan's settings, and it becomes fan[0].
    // A config written before "fans" existed therefore lands in exactly the
    // shape it always had, with nfan == 1 meaning "apply to every fan".
    (void)parse_fan(d, &c->fan[0], "");
    c->nfan = 1;

    // "fans": [ {...}, {...} ] — per-fan overrides. Each entry starts from the
    // top-level settings, so a fan only has to state what differs.
    id fv = d[@"fans"];
    NSArray *fans = [fv isKindOfClass:[NSArray class]] ? fv : nil;
    if (fv && (!fans || fans.count == 0)) {
        // Silently dropping this discarded EVERY per-fan setting while apply
        // reported success — the one outcome apply is meant to make impossible.
        g_config_rejects++;
        fprintf(stderr, "config: \"fans\" must be a non-empty array\n");
    }
    if (fans && fans.count > MAX_FANS) {
        g_config_rejects++;
        fprintf(stderr, "config: \"fans\" has %lu entries, at most %d are used\n",
                (unsigned long)fans.count, MAX_FANS);
    }
    if (fans && fans.count > 0) {
        // Snapshot the top level FIRST. Inheriting from c->fan[0] as we go would
        // make fans[1] inherit fans[0]'s overrides, so setting fan 0 to
        // "constant" would silently make every later fan constant too.
        fanconf_t base = c->fan[0];
        int n = 0, applied = 0;
        for (id fd in fans) {
            if (n >= MAX_FANS) break;
            c->fan[n] = base;                        // inherit, then override
            if ([fd isKindOfClass:[NSDictionary class]]) {
                char lbl[16]; snprintf(lbl, sizeof lbl, "fans[%d].", n);
                applied += parse_fan(fd, &c->fan[n], lbl);
                warn_unknown_keys(fd, lbl);
            } else {
                g_config_rejects++;
                fprintf(stderr, "config: ignoring fans[%d] (want an object)\n", n);
            }
            n++;
        }
        if (n > 0) {
            c->nfan = n;
            // A single entry that changed NOTHING the daemon parses — the shape
            // FanBar leaves behind when a fan is named and the split is then
            // collapsed — is not an ambiguity worth warning about on every
            // startup, reload and status. "name" is the app's, not ours.
            c->fans_explicit = (n > 1) || applied > 0;
        }
    }

    // A constant with no speed is not a configuration, it is a fan handed back
    // to macOS under a label that promises the opposite. Checked on the MERGED
    // fans, not on the top level: with a "fans" array the top level is only a
    // template, so `{"mode":"constant","fans":[{"rpm":2000},{"rpm":2500}]}` —
    // the natural way to write "both constant, different speeds" — was refused
    // for a template field nothing ever reads.
    for (int i = 0; i < c->nfan; i++)
        if (c->fan[i].mode == FAN_CONSTANT && c->fan[i].rpm <= 0) {
            g_config_rejects++;
            if (c->nfan == 1)
                fprintf(stderr, "config: mode \"constant\" needs a positive \"rpm\"\n");
            else
                fprintf(stderr, "config: fans[%d] mode \"constant\" needs a positive "
                                "\"rpm\"\n", i);
        }

    warn_unknown_keys(d, "");
    return 0;
}

// Shared by both curves so their validation can never drift apart.
static void parse_curve(id cv, curve_pt *dst, int *ndst, const char *name) {
    if (!cv) return;
    curve_pt tmp[MAX_CURVE];
    int k = 0, ok = [cv isKindOfClass:[NSArray class]] && [cv count] >= 2 && [cv count] <= MAX_CURVE;
    if (ok) {
        for (id row in cv) {
            double t, p;
            if (![row isKindOfClass:[NSArray class]] || [row count] != 2 ||
                !num_in_range(row[0], -50, 150, &t) || !num_in_range(row[1], 0, 100, &p) ||
                // temps strictly ascending or interpolation breaks; duty
                // non-decreasing or the curve can cool less when hotter
                (k > 0 && (t <= tmp[k-1].t || p < tmp[k-1].pct))) {
                ok = 0;
                break;
            }
            tmp[k++] = (curve_pt){t, p};
        }
    }
    if (ok && k >= 2) { memcpy(dst, tmp, sizeof(curve_pt) * (size_t)k); *ndst = k; }
    else {
        g_config_rejects++;
        fprintf(stderr, "config: bad \"%s\" (need 2-%d numeric rows, temps ascending, "
                        "pct 0-100)\n", name, MAX_CURVE);
    }
}

// True when running on battery. Read fresh each tick: the answer changes when a
// cable is plugged in, which is exactly when the trade-off changes too.
static int on_battery(void) {
    CFTypeRef blob = IOPSCopyPowerSourcesInfo();
    if (!blob) return 0;
    CFStringRef src = IOPSGetProvidingPowerSourceType(blob);
    int batt = src && CFEqual(src, CFSTR(kIOPMBatteryPowerKey));
    CFRelease(blob);
    return batt;
}

static double curve_pct_of(const curve_pt *cv, int n, double t) {
    if (t <= cv[0].t) return cv[0].pct;
    for (int i = 1; i < n; i++) {
        if (t <= cv[i].t) {
            double span = cv[i].t - cv[i-1].t;   // > 0, validated at load
            double f = (t - cv[i-1].t) / span;
            return cv[i-1].pct + f * (cv[i].pct - cv[i-1].pct);
        }
    }
    return cv[n - 1].pct;
}

static double curve_pct(const fanconf_t *f, double t) {
    return curve_pct_of(f->curve, f->ncurve, t);
}

// ---------------------------------------------------------------- discovery

/// `md` is stored rather than rebuilt because the mode key is NOT the same on
/// every generation: uppercase F<i>Md through M4, lowercase F<i>md on M5. A
/// daemon that only knows the uppercase form does not merely fail to arm on an
/// M5 — it fails the probe and reports "no controllable fans found".
typedef struct { char key[5]; char md[8]; float mn, mx; } fan_t;

static fan_t g_fan[MAX_FANS];
static int   g_nfan = 0;

/// Discovered sensors PER FAN. Duplicated rather than shared because each fan
/// may be bound to a different set, and 8 x 256 x 5 bytes is not worth a level
/// of indirection.
static char g_sensor[MAX_FANS][MAX_SENSORS][5];
static int  g_nsensor[MAX_FANS];
static int  g_sensor_alias[MAX_FANS];   // fans with an identical list share one read

// Verify up front that the two registers we will write have the width and type
// we assume, so a firmware change surfaces as a clean refusal to start.
/// Verifies the two registers this daemon writes, and reports WHICH spelling of
/// the mode key this machine uses — the caller stores it, because rebuilding it
/// from a hardcoded format string is how an M5 ends up reporting that it has no
/// controllable fans.
static int fan_probe_keys(int i, char *md_out, size_t md_len) {
    char k[8];
    snprintf(k, sizeof k, "F%dMd", i);
    if (smc_check_key(k, "ui8 ", 1) != 0) {
        // M5 renamed it to lowercase. Probing both costs one extra failed read
        // on machines that do not need it.
        snprintf(k, sizeof k, "F%dmd", i);
        if (smc_check_key(k, "ui8 ", 1) != 0) return -1;
    }
    snprintf(md_out, md_len, "%s", k);
    snprintf(k, sizeof k, "F%dTg", i);
    if (smc_check_key(k, "flt ", 4) != 0) return -1;
    return 0;
}

static int discover_fans(void) {
    uint8_t n = 0;
    if (smc_read_u8("FNum", &n) != 0) return -1;
    if (n > MAX_FANS) n = MAX_FANS;
    g_nfan = 0;
    for (int i = 0; i < n; i++) {
        char kmn[8], kmx[8];
        snprintf(kmn, sizeof kmn, "F%dMn", i);
        snprintf(kmx, sizeof kmx, "F%dMx", i);
        float mn, mx;
        if (smc_read_flt(kmn, &mn) != 0 || smc_read_flt(kmx, &mx) != 0) continue;
        if (!isfinite(mn) || !isfinite(mx) || !(mx > mn) || mn < 0) continue;
        char md[8];
        if (fan_probe_keys(i, md, sizeof md) != 0) {
            fprintf(stderr, "fan %d: F%dMd/F%dmd/F%dTg not the expected type, skipping\n",
                    i, i, i, i);
            continue;
        }
        snprintf(g_fan[g_nfan].md, sizeof g_fan[g_nfan].md, "%s", md);
        snprintf(g_fan[g_nfan].key, sizeof g_fan[g_nfan].key, "F%d", i);
        g_fan[g_nfan].mn = mn;
        g_fan[g_nfan].mx = mx;
        g_nfan++;
    }
    return g_nfan > 0 ? 0 : -1;
}

// Walk the whole key table once and keep 4-byte float sensors whose name starts
// with a configured prefix. Individual sensors are still range-checked on every
// read, because power-gated domains report nonsense.
static int discover_sensors(const config_t *c) {
    keyinfo_t ki; uint8_t buf[32];
    if (smc_read_raw(s2k("#KEY"), &ki, buf) != 0) return -1;
    uint32_t total = ((uint32_t)buf[0] << 24) | ((uint32_t)buf[1] << 16) |
                     ((uint32_t)buf[2] << 8) | buf[3];

    int nfan = g_nfan > 0 ? g_nfan : 1;
    for (int f = 0; f < nfan; f++) g_nsensor[f] = 0;

    // One walk of the key table, matched against every fan's prefixes — the
    // walk is ~700 IOKit round-trips and doing it per fan would multiply that
    // for no gain, since most configs give every fan the same list.
    for (uint32_t i = 0; i < total; i++) {
        SMCParam in = {0}, out = {0};
        in.data8 = SMC_CMD_READ_INDEX;
        in.data32 = i;
        if (smc_call(&in, &out) != kIOReturnSuccess || out.result) continue;

        char name[5]; k2s(out.key, name);
        int wanted = 0;
        for (int f = 0; f < nfan; f++) {
            const fanconf_t *fc = fan_conf(c, f);
            for (int p = 0; p < fc->nprefix; p++)
                if (strncmp(name, fc->prefixes[p], strlen(fc->prefixes[p])) == 0) {
                    wanted = 1; break;
                }
        }
        if (!wanted) continue;

        float v;
        if (smc_read_flt(name, &v) != 0) continue;   // also filters non-'flt' types
        for (int f = 0; f < nfan; f++) {
            const fanconf_t *fc = fan_conf(c, f);
            if (g_nsensor[f] >= MAX_SENSORS) continue;
            for (int p = 0; p < fc->nprefix; p++)
                if (strncmp(name, fc->prefixes[p], strlen(fc->prefixes[p])) == 0) {
                    memcpy(g_sensor[f][g_nsensor[f]++], name, 5);
                    break;
                }
        }
    }
    // Most configs give every fan the same list. Reading it once and sharing
    // the answer keeps a 2-fan machine at one SMC sweep per tick instead of two.
    for (int f = 0; f < nfan; f++) {
        g_sensor_alias[f] = f;
        for (int j = 0; j < f; j++)
            if (g_nsensor[j] == g_nsensor[f] &&
                memcmp(g_sensor[j], g_sensor[f],
                       (size_t)g_nsensor[f] * sizeof g_sensor[0][0]) == 0) {
                g_sensor_alias[f] = g_sensor_alias[j];
                break;
            }
    }
    // Named per fan, but NOT fatal. A one-character typo in one fan's
    // "sensors" used to pass silently — that fan was released to macOS on
    // every tick forever and nothing was printed, since the blackout warning
    // only fires when NO fan has a reading. Refusing outright was worse: the
    // daemon then failed to start at all (launchd restart loop, no fan control
    // whatsoever), and because every verb dispatches after discovery, `fanctl
    // auto` and `fanctl standby 0` — the escape hatches — died with it.
    // So: say which fan, keep running, and let the caller decide.
    for (int f = 0; f < nfan; f++)
        if (g_nsensor[f] == 0)
            fprintf(stderr, "fanctl: fan%d matched no sensor key\n", f);
    for (int f = 0; f < nfan; f++) if (g_nsensor[f] > 0) return 0;
    return -1;
}

/// A fan whose sensors matched nothing is released every tick. That is correct
/// but invisible, so it is stated once at startup and once per reload — and
/// only for fans that actually need a reading, since an "off" fan is released
/// anyway and a constant fan only loses its force-max escape.
/// `fan_conf` falls back to entry 0 for a fan past the end of "fans", so a
/// 2-entry array on a 3-fan Mac pins fan 2 to whatever fan 0 does — including a
/// constant rpm — and nothing in the file says so. The GUI always pads the
/// array, so this is only reachable by hand-edited JSON; still worth a line.
/// Publishes the holds to a world-READABLE mirror, atomically.
///
/// The state directory is 0700 root-only on purpose: it is a control surface,
/// and anything that can write a standby file there can stand the daemon down.
/// But READING it is harmless, and without it FanBar could not tell that a
/// precool or a standby was in force — so its status line said "曲线控制" while
/// the fans were pinned at a precool floor, and its 全速模式 checkbox reported
/// itself on during a standby that made it do nothing. Two deadlines and a
/// percentage leak nothing; the mirror is the honest way to share them.
///
/// `updated` lets a reader tell "no hold" from "daemon is not running".
/// The stock share currently in force per fan, or -1 where nothing is measured
/// yet. Published rather than recomputed by readers: the widget is sandboxed and
/// cannot open /etc at all, and the temperature the lookup needs only exists in
/// the control loop. One computation, one reader — the same rule the precool and
/// standby deadlines already follow.
static double g_stock_now[MAX_FANS];
/// The same figure as an rpm. Published rather than reconstructed by the reader:
/// 0% of a 1200-5779 fan is 1200 rpm by arithmetic and 0 rpm in fact — macOS
/// parks these below their own reported minimum — so a UI deriving rpm from the
/// percentage would print "原厂 ~1200 rpm" for a fan that is standing still.
static double g_stock_rpm_now[MAX_FANS];
/// The SMC result byte from the last refused arm, or 0 when nothing was refused.
///
/// The daemon has always KNOWN when the firmware refuses to hand over the fans —
/// it logs the code — but it never told the app, so the window could only ever
/// show what you CONFIGURED. On a Mac whose firmware holds the fans in system
/// mode (0x82, seen on M4) that reads as "max mode" over fans sitting at off,
/// with nothing on screen saying why. Announcing the failure is more useful than
/// any amount of correct-looking status.
static uint8_t g_arm_refused = 0;
/// What F<i>Md actually reads after a refused arm. The result byte says the
/// write was rejected; this says what state the firmware is holding instead —
/// 0 auto, 1 manual, 3 "system", which is the one that means the fans are not
/// available to anyone but the firmware. Reading it back costs one SMC read on
/// a path that has already failed, and it is the difference between "refused"
/// and a diagnosis someone can act on.
static uint8_t g_arm_mode = 0;

static void publish_state(time_t precool_end, double precool_pct, time_t standby_end) {
    static time_t last_pc = -1, last_sb = -1, last_write = 0;
    time_t now = time(NULL);
    // On change, or every 30s so a reader can detect a dead daemon by staleness.
    if (precool_end == last_pc && standby_end == last_sb && now - last_write < 30) return;
    last_pc = precool_end; last_sb = standby_end; last_write = now;

    char tmp[] = "/var/run/fanctl.status.XXXXXX";
    int fd = mkstemp(tmp);
    if (fd < 0) return;                       // best effort; never fatal
    char b[512];
    int n = snprintf(b, sizeof b,
                     "{\"updated\":%lld,\"precool_until\":%lld,"
                     "\"precool_pct\":%.0f,\"standby_until\":%lld,"
                     "\"arm_refused\":%d,\"arm_mode\":%d,\"stock_pct\":[",
                     (long long)now, (long long)precool_end, precool_pct,
                     (long long)standby_end, (int)g_arm_refused, (int)g_arm_mode);
    for (int i = 0; i < g_nfan && n > 0 && n < (int)sizeof b - 24; i++)
        n += snprintf(b + n, sizeof b - n, "%s%.1f", i ? "," : "", g_stock_now[i]);
    if (n > 0 && n < (int)sizeof b - 24)
        n += snprintf(b + n, sizeof b - n, "],\"stock_rpm\":[");
    for (int i = 0; i < g_nfan && n > 0 && n < (int)sizeof b - 24; i++)
        n += snprintf(b + n, sizeof b - n, "%s%.0f", i ? "," : "", g_stock_rpm_now[i]);
    if (n > 0 && n < (int)sizeof b - 4) n += snprintf(b + n, sizeof b - n, "]}\n");
    int ok = n > 0 && n < (int)sizeof b && write(fd, b, (size_t)n) == n;
    fchmod(fd, 0644);
    close(fd);
    if (ok) { if (rename(tmp, "/var/run/fanctl.status") != 0) unlink(tmp); }
    else unlink(tmp);
}

/// The machine this is running on. Both the calibration report and the stock
/// baseline record it so a file copied from another Mac is detectable rather
/// than silently believed — which is precisely the failure both files exist to
/// end. Static buffer: single-threaded, read-only to callers.
static const char *hw_model(void) {
    static char model[64];
    if (!model[0]) {
        size_t ml = sizeof model;
        if (sysctlbyname("hw.model", model, &ml, NULL, 0) != 0 || !model[0])
            snprintf(model, sizeof model, "?");
    }
    return model;
}

/// Whether any fan can be driven without a temperature. A constant speed needs
/// no reading — only its force-max stop does — so a config made entirely of
/// constants must run on a Mac whose sensor FourCCs are unknown. That is the
/// machine `calibrate` exists for, and refusing to start there left the fans on
/// macOS auto inside a 30-second launchd restart loop.
static int any_sensorless_fan(const config_t *c) {
    for (int i = 0; i < g_nfan; i++) {
        const fanconf_t *f = fan_conf(c, i);
        if (f->mode == FAN_CONSTANT && f->rpm > 0) return 1;
    }
    return 0;
}

/// Whether anything at all is configured to act. Distinct from "the sensors
/// failed": a machine with every fan on 交给系统 is a deliberate choice, and
/// blaming the sensors for it in the log every heartbeat is a false alarm.
static int any_fan_wants_control(const config_t *c) {
    for (int i = 0; i < g_nfan; i++)
        if (fan_conf(c, i)->mode != FAN_OFF) return 1;
    return 0;
}

/// Any fan at all, not fan 0: a curve_battery on the second fan switched
/// silently while the log said the power source changed and nothing else.
static int any_batt_curve(const config_t *c) {
    for (int i = 0; i < g_nfan; i++)
        if (fan_conf(c, i)->ncurve_batt >= 2) return 1;
    return 0;
}

/// One line describing what the fans will actually do — a curve range only for
/// the fans that follow one. Static buffer: single-threaded, called from the
/// log path only.
static const char *mode_summary(const config_t *c) {
    static char buf[192];
    size_t n = 0;
    buf[0] = 0;
    // The curve actually in force. control_step switches to curve_batt whenever
    // it has >= 2 points and the machine is unplugged, so quoting the mains
    // range unconditionally announced a band the fans were not following.
    int batt = on_battery();
    for (int i = 0; i < g_nfan && n < sizeof buf - 1; i++) {
        const fanconf_t *f = fan_conf(c, i);
        int w;
        if (f->mode == FAN_CURVE) {
            int on_batt_curve = batt && f->ncurve_batt >= 2;
            const curve_pt *cv = on_batt_curve ? f->curve_batt : f->curve;
            int nc = on_batt_curve ? f->ncurve_batt : f->ncurve;
            w = snprintf(buf + n, sizeof buf - n, "%sfan%d curve %.0fC..%.0fC%s",
                         n ? ", " : "", i, cv[0].t, cv[nc - 1].t,
                         on_batt_curve ? "(电池)" : "");
        }
        else if (f->mode == FAN_CONSTANT)
            w = snprintf(buf + n, sizeof buf - n, "%sfan%d constant %.0f rpm",
                         n ? ", " : "", i, f->rpm);
        else
            w = snprintf(buf + n, sizeof buf - n, "%sfan%d auto", n ? ", " : "", i);
        if (w < 0) break;
        n += (size_t)w;
    }
    return buf;
}

static void warn_short_fan_array(const config_t *c) {
    if (!c->fans_explicit) return;
    if (c->nfan < g_nfan)
        fprintf(stderr, "fanctl: \"fans\" has %d entr%s but this machine has %d fans; "
                        "fan%d..%d will follow fans[0]\n",
                c->nfan, c->nfan == 1 ? "y" : "ies", g_nfan,
                c->nfan, g_nfan - 1);
    else if (c->nfan > g_nfan)
        fprintf(stderr, "fanctl: \"fans\" has %d entries but this machine has %d fans; "
                        "the extra ones do nothing\n", c->nfan, g_nfan);
    fflush(stderr);
}

static void warn_blind_fans(const config_t *c) {
    for (int i = 0; i < g_nfan; i++) {
        if (g_nsensor[i] > 0) continue;
        const fanconf_t *f = fan_conf(c, i);
        if (f->mode == FAN_OFF) continue;
        if (f->mode == FAN_CONSTANT)
            fprintf(stderr, "fanctl: fan%d has no sensor — it will hold %.0f rpm but "
                            "loses the force_max_above_c safety stop\n", i, f->rpm);
        else
            fprintf(stderr, "fanctl: fan%d has no sensor — it will stay on macOS's "
                            "own control; check its \"sensors\"\n", i);
    }
    fflush(stderr);
}

// Hottest plausible sensor reading. Returns -1 if nothing sane was found, which
// the caller must treat as a reason to release control rather than guess.
static double hot_temp_of(int fan, char *which) {
    double best = -1;
    for (int i = 0; i < g_nsensor[fan]; i++) {
        float v;
        if (smc_read_flt(g_sensor[fan][i], &v) != 0) continue;
        if (!(v > 1.0f && v < 125.0f)) continue;     // rejects 0 from gated domains and NaN
        if (v > best) { best = v; if (which) memcpy(which, g_sensor[fan][i], 5); }
    }
    return best;
}


// ------------------------------------------------------------- fan commands

static int fan_set_mode(int i, uint8_t mode) {
    return smc_write_u8(g_fan[i].md, mode);
}


// NaN-safe: written as a positive test so a NaN falls through to the minimum
// rather than sailing past both comparisons.
static float fan_clamp(int i, double rpm) {
    if (!(rpm >= g_fan[i].mn)) return g_fan[i].mn;
    if (rpm > g_fan[i].mx) return g_fan[i].mx;
    return (float)rpm;
}

static int fan_set_target(int i, double rpm) {
    char k[8];
    snprintf(k, sizeof k, "%sTg", g_fan[i].key);
    return smc_write_flt(k, fan_clamp(i, rpm));
}

static int fan_mode(int i, uint8_t *mode) {
    return smc_read_u8(g_fan[i].md, mode);
}

// ---------------------------------------------------------------------------
// Asking the firmware to yield the fans (M3 and later).
//
// From M3 on, thermalmonitord holds the fans in mode 3 ("system") and the SMC
// rejects a manual-mode write with result 0x82. The documented way out is a
// diagnostic flag: write Ftst=1, wait for the thermal manager to let go, then
// the mode write is accepted. Writing Ftst=0 hands control back.
//
// PROVENANCE, because this is the one register here not established on hardware
// I own: two independent public reports describe the same sequence — the key,
// its ui8 type and the poll are documented at github.com/agoodkind/macos-smc-fan,
// and tw93/Mole#1119 reports the identical fix — and Macs Fan Control 1.5.21 is
// observed doing it successfully on the same M4 hardware. It is a one-byte 0/1
// diagnostic flag, not a guess at an unknown register.
//
// CONFIRMED WORKING on an M4 by the person who owns one — the fans arm and are
// controllable there. Still not something I can regression-test: this machine is
// an M1 Pro, where the branch is unreachable, so nothing here will notice if a
// future change breaks it. That is why it checks its own work rather than
// trusting the write: the mode is read back, and anything short of MANUAL puts
// the flag straight back to 0. The worst state it can leave behind is the one it
// started from.
#define UNLOCK_KEY "Ftst"

/// Whether THIS process set the flag. Only the setter clears it, so a machine
/// where something else had already set it is left alone.
static int g_unlocked = 0;

/// Whether this Mac has the flag at all. M1 does not need it; M5 does not have
/// it. Probed once.
static int unlock_available(void) {
    static int checked = 0, present = 0;
    if (!checked) { checked = 1; present = smc_check_key(UNLOCK_KEY, "ui8 ", 1) == 0; }
    return present;
}

/// Returns 0 once fan `i` is genuinely in MANUAL, -1 otherwise.
static int fan_unlock_and_arm(int i) {
    if (!unlock_available()) return -1;
    if (smc_write_u8(UNLOCK_KEY, 1) != 0) return -1;
    g_unlocked = 1;

    // Polled, not a fixed 3-6s sleep: the handover is the thing being waited
    // for and it is directly observable. 10s cap — a machine that has not
    // yielded by then is not going to.
    for (int t = 0; t < 100; t++) {
        uint8_t md = 3;
        if (fan_mode(i, &md) == 0 && md != 3 && fan_set_mode(i, 1) == 0) {
            // Verified, not assumed. This entire path exists because a write
            // that returns success is not the same as control being granted.
            uint8_t back = 0;
            if (fan_mode(i, &back) == 0 && back == 1) return 0;
        }
        usleep(100000);
    }
    // Never leave the flag set on a machine we failed to take. thermalmonitord
    // reclaims within seconds of it returning to 0, which is precisely the
    // state we want to be in.
    smc_write_u8(UNLOCK_KEY, 0);
    g_unlocked = 0;
    return -1;
}

/// Hands the diagnostic flag back, once the last fan has been released.
static void fans_relock(void) {
    if (!g_unlocked) return;
    smc_write_u8(UNLOCK_KEY, 0);
    g_unlocked = 0;
}

static int fan_actual(int i, float *rpm) {
    char k[8];
    snprintf(k, sizeof k, "%sAc", g_fan[i].key);
    return smc_read_flt(k, rpm);
}

static int fan_target(int i, float *rpm) {
    char k[8];
    snprintf(k, sizeof k, "%sTg", g_fan[i].key);
    return smc_read_flt(k, rpm);
}

// ---------------------------------------------------------------------------
// The stock baseline: what macOS commands when we are NOT in control.
//
// This used to be three literals — 2310 rpm, a 1200-5779 range, 24.2% — measured
// once on a MacBookPro18,3 and then compiled into the daemon, into the menu bar
// app, into the widget and into advisor.py. Every "better than not installing
// this" claim in the product was made against them, and on any other Mac they
// are not approximately right, they are confidently wrong: a machine whose stock
// hold is 45% of its range gets a 30% floor, and arming REDUCES its airflow —
// the one outcome min_duty_pct exists to prevent.
//
// So measure it instead, and measure it for free. This daemon's normal idle
// state is "released" (the default curve's foot is 72C and this machine's median
// max-die is 67.4C), so simply running is already a continuous observation of
// what macOS does unaided. No burn-in, no user action, no calibration step —
// only the discipline to record what is already passing through.
#define STOCK_LO_C     40
#define STOCK_BUCKET_C  5
#define STOCK_NBUCKET  14                       // 40C .. 110C
// 12, not 30. The threshold exists to reject a handful of transient samples,
// and the settle gate already removes the coast-down that produces them — so
// what is left is steady state, where twelve readings say the same thing as
// thirty. It also has to be reachable from a calibrate run: a 60s burn sweeps
// several 5C buckets, and at 30 the run could heat the machine, observe macOS
// perfectly, and still conclude it had learned nothing.
#define STOCK_MIN_N    12
#define STOCK_DECAY_N 2000                      // keep the mean able to move
#define STOCK_PATH "/etc/fanctl.stock.json"

typedef struct { double sum; int n; } stock_bucket_t;
static stock_bucket_t g_stock[MAX_FANS][STOCK_NBUCKET];
/// What the FILE held the last time this process read or wrote it. g_stock minus
/// this is "what we measured ourselves", and that difference is what the file
/// should gain.
///
/// The daemon and a `calibrate` run both own this table — the daemon measures
/// the idle band continuously, calibrate measures the hot band the daemon
/// structurally cannot see — so "whoever saved last wins" silently erased the
/// other's half. Keeping only-if-empty was no better: it could not tell three
/// samples this process happened to take from eighty the other process had, so
/// a fresh calibration was overwritten by an idle measurement within ten
/// minutes, with the reference line quietly sliding back down.
///
/// Comparing sample COUNTS instead does not work either: stock_observe halves
/// both fields at STOCK_DECAY_N, so n is not monotonic, and a bucket past that
/// bound would freeze forever against a larger number on disk.
static stock_bucket_t g_stock_base[MAX_FANS][STOCK_NBUCKET];
static int g_stock_dirty = 0;
/// Consecutive ticks fan i has been released. A fan handed back takes ~14s to
/// coast down to what macOS wants; sampling inside that transient would record
/// OUR last command as if it were Apple's.
static int g_released_ticks[MAX_FANS];

static int stock_bucket_of(double t) {
    int b = (int)((t - STOCK_LO_C) / STOCK_BUCKET_C);
    if (b < 0) b = 0;
    if (b >= STOCK_NBUCKET) b = STOCK_NBUCKET - 1;
    return b;
}

/// Record one observation of fan i, if this fan is genuinely on macOS right now.
static void stock_observe(int i, double t, int released, int settle_ticks) {
    if (!released) { g_released_ticks[i] = 0; return; }
    if (g_released_ticks[i] < settle_ticks) { g_released_ticks[i]++; return; }
    if (t < STOCK_LO_C) return;                 // no reading, or too cold to mean anything
    float rpm;
    // ZERO IS DATA, and it is the most important datum here. Measured on this
    // machine: at 67C released, macOS runs both fans at 0 rpm, while the daemon
    // was commanding 2574. Discarding rpm <= 0 as "not a real sample" — which
    // this did — threw away every observation the idle state produces and left
    // the table permanently empty, which is exactly how it behaved for the first
    // four minutes of its life.
    //
    // Only a failed READ is not a sample. A stopped fan is macOS's answer.
    if (fan_actual(i, &rpm) != 0 || rpm < 0) return;
    stock_bucket_t *b = &g_stock[i][stock_bucket_of(t)];
    if (b->n >= STOCK_DECAY_N) { b->sum /= 2; b->n /= 2; }   // stay able to learn
    b->sum += rpm; b->n++;
    g_stock_dirty = 1;
}

/// What macOS was measured holding fan i at, at temperature t. Fills `pct` (of
/// that fan's own range) and `rpm`. Returns -1 when there is not yet enough
/// evidence to say anything at all.
///
/// A NOTE ON THE MODEL, because it is an approximation and pretending otherwise
/// is how the constant it replaces went wrong. macOS does not choose fan speed
/// from die temperature alone — it responds to sustained power, so the same 67C
/// reads 0 rpm on a machine coasting down and ~2300 rpm on one holding a load.
/// A temperature-bucketed table cannot express that. It does not have to: the
/// value is only ever used as a FLOOR, via max(config, measured), so an
/// under-measurement changes nothing and an over-measurement cannot happen —
/// every number here was really observed on this fan of this machine.
///
/// The band that matters most (above the curve's foot, where the daemon arms) is
/// also the band it is released in least, so it fills in slowly: from `standby`,
/// and from loads that heat the machine without crossing the foot.
static double stock_lookup(int i, double t, double *rpm_out) {
    double span = g_fan[i].mx - g_fan[i].mn;
    if (span <= 0) return -1;
    int b = stock_bucket_of(t);
    if (g_stock[i][b].n < STOCK_MIN_N) {
        // No data at this temperature. Fall back to the highest populated bucket
        // AT OR BELOW it, and to nothing at all if there is none.
        //
        // Not "the hottest bucket with data", which is what this did first. A
        // fan's stock speed does not fall as the machine gets hotter, so a
        // measurement taken at a LOWER temperature is a valid lower bound here —
        // but one taken HIGHER is not a bound at all, it is a different
        // machine state. With only a calibration on file (this machine: 85-99C)
        // the old rule answered "24% of range" for a 67C idle it had never
        // observed, and the floor would have held the fans up at a temperature
        // where macOS runs them stopped. Louder than necessary, justified by a
        // measurement of something else.
        //
        // Returning -1 leaves min_duty_pct standing, which is the honest answer
        // to "we have not measured this yet".
        int best = -1;
        for (int k = 0; k <= b && k < STOCK_NBUCKET; k++)
            if (g_stock[i][k].n >= STOCK_MIN_N) best = k;
        if (best < 0) return -1;
        b = best;
    }
    double rpm = g_stock[i][b].sum / g_stock[i][b].n;
    if (rpm_out) *rpm_out = rpm;
    double pct = (rpm - g_fan[i].mn) / span * 100.0;
    return pct < 0 ? 0 : (pct > 100 ? 100 : pct);
}

static void stock_load(int only_empty);

/// Two processes own this table. The daemon measures the idle band continuously;
/// `calibrate` measures the hot band, which the daemon structurally cannot see
/// (above the curve's foot it is holding the fans, not watching them). Both save
/// to the same file, so a plain write meant whoever saved last erased the
/// other's half — and since the daemon saves every ten minutes, that was always
/// going to be the calibration.
///
/// Each bucket belongs to whoever has data for it. Before writing, adopt from
/// disk every bucket this process has not measured itself; the result is the
/// union, and it also lets a running daemon pick up a calibration without a
/// restart.
static void stock_save(void) {
    if (!g_stock_dirty) return;
    stock_load(1);
    char tmp[] = STOCK_PATH ".XXXXXX";
    int fd = mkstemp(tmp);
    if (fd < 0) return;                          // best effort; never fatal
    FILE *f = fdopen(fd, "w");
    if (!f) { close(fd); unlink(tmp); return; }
    // min_n is WRITTEN OUT, not just applied here. advisor.py reads this same
    // file and had its own copy of the threshold; the two silently disagreed the
    // moment this constant was tuned (30 -> 12), so the daemon was acting on a
    // bucket the advisor was calling insufficient. A judgement rule that lives
    // in two places is a judgement rule that will differ.
    fprintf(f, "{\"hw_model\":\"%s\",\"updated\":%lld,\"min_n\":%d,\"fans\":[",
            hw_model(), (long long)time(NULL), STOCK_MIN_N);
    for (int i = 0; i < g_nfan; i++) {
        fprintf(f, "%s{\"index\":%d,\"min\":%.0f,\"max\":%.0f,\"buckets\":[",
                i ? "," : "", i, (double)g_fan[i].mn, (double)g_fan[i].mx);
        int first = 1;
        for (int k = 0; k < STOCK_NBUCKET; k++) {
            if (g_stock[i][k].n <= 0) continue;
            fprintf(f, "%s{\"c\":%d,\"rpm\":%.0f,\"n\":%d}", first ? "" : ",",
                    STOCK_LO_C + k * STOCK_BUCKET_C,
                    g_stock[i][k].sum / g_stock[i][k].n, g_stock[i][k].n);
            first = 0;
        }
        fprintf(f, "]}");
    }
    fprintf(f, "]}\n");
    int ok = fflush(f) == 0;
    fchmod(fileno(f), 0644);                     // the app reads this
    fclose(f);
    if (ok && rename(tmp, STOCK_PATH) == 0) {
        g_stock_dirty = 0;
        // The file now says exactly what we hold, so our next contribution is
        // measured from here.
        memcpy(g_stock_base, g_stock, sizeof g_stock_base);
    } else unlink(tmp);
}

/// Adopt anything the file has gained since we last looked.
///
/// Needed because the merge in stock_save() sits behind `g_stock_dirty`, and a
/// daemon on a busy machine is never dirty: above the curve's foot it is holding
/// the fans, so it observes nothing and never saves — and therefore never picked
/// up the calibration that had just measured the exact band it cannot see. The
/// symptom was a fresh `calibrate` writing a perfectly good table that the
/// running daemon went on publishing as "not measured".
static void stock_refresh(void) {
    static time_t seen = 0;
    struct stat st;
    if (stat(STOCK_PATH, &st) != 0) return;
    if (st.st_mtime == seen) return;
    seen = st.st_mtime;
    stock_load(1);                     // only buckets we have nothing for
}

/// Restore what was measured before. Discarded outright on a different machine —
/// the same policy the calibration report uses, and for the same reason: a
/// baseline carried onto other hardware is exactly the defect this replaces.
static void stock_load(int only_empty) {
    NSData *d = [NSData dataWithContentsOfFile:@STOCK_PATH];
    if (!d) return;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![j isKindOfClass:NSDictionary.class]) return;
    NSString *m = j[@"hw_model"];
    if (![m isKindOfClass:NSString.class] || strcmp(m.UTF8String, hw_model()) != 0) {
        fprintf(stderr, "fanctl: stock baseline was measured on a different Mac; discarding\n");
        return;
    }
    NSArray *fans = j[@"fans"];
    if (![fans isKindOfClass:NSArray.class]) return;
    for (NSDictionary *fd in fans) {
        if (![fd isKindOfClass:NSDictionary.class]) continue;
        int i = [fd[@"index"] intValue];
        if (i < 0 || i >= g_nfan) continue;
        NSArray *bs = fd[@"buckets"];
        if (![bs isKindOfClass:NSArray.class]) continue;
        for (NSDictionary *b in bs) {
            if (![b isKindOfClass:NSDictionary.class]) continue;
            int c = [b[@"c"] intValue], n = [b[@"n"] intValue];
            double rpm = [b[@"rpm"] doubleValue];
            // rpm == 0 is KEPT. stock_observe records it deliberately — macOS
            // stops these fans at idle and that is the single most important
            // observation in the table — and stock_save writes it out. Dropping
            // it here made the round trip lossy: the bucket came back as
            // "unmeasured", and because stock_save merges through this same
            // loader, the NEXT save erased it from the file entirely.
            if (n <= 0 || rpm < 0) continue;
            int k = stock_bucket_of(c);
            if (only_empty) {
                // Add only what the file has gained since we last saw it, so
                // both processes' samples survive. A bucket belongs to neither
                // writer alone; it belongs to both.
                int    dn   = n - g_stock_base[i][k].n;
                double dsum = rpm * n - g_stock_base[i][k].sum;
                if (dn > 0) { g_stock[i][k].sum += dsum; g_stock[i][k].n += dn; }
            } else {
                g_stock[i][k].sum = rpm * n;
                g_stock[i][k].n   = n;
            }
            g_stock_base[i][k].sum = rpm * n;
            g_stock_base[i][k].n   = n;
        }
    }
}


// Last target successfully commanded per fan, or -1 when there is nothing to
// verify against. File scope so every release path can invalidate it.
static double g_last_cmd[MAX_FANS];

// Returns the number of fans that refused to release.
static int release_all(void) {
    int bad = 0;
    for (int i = 0; i < g_nfan; i++)
        if (fan_set_mode(i, 0) != 0) bad++;
    // AFTER the fans are back on auto, never before: dropping the diagnostic
    // flag first lets thermalmonitord reclaim while some fan is still pinned in
    // manual, which is the one ordering that can strand a fan.
    fans_relock();
    return bad;
}

// Give the fans back and forget the ramp state, so control always resumes from
// the fans' real speed rather than a stale command.
//
// This must ask the hardware rather than trust `armed`. On this machine the
// daemon's normal idle state is "released", which issues no writes at all, so a
// release gated on our own cached belief would never recover fans that a
// SIGKILLed predecessor left in manual — the log would claim "released to auto"
// forever while the fans stayed pinned.
/// Hands ONE fan back to macOS. Reads the hardware rather than trusting a
/// cached flag — that was a round-2 critical regression.
static int g_stall[MAX_FANS];
/// Ticks this fan has been continuously held at a settled command. Reset
/// whenever it is released, so a re-arm starts the grace period again.
static int g_armed_ticks[MAX_FANS];

static void step_aside_one(int i, double *cmd_rpm) {
    uint8_t md = 1;                                      // assume the worst if the read fails
    if (fan_mode(i, &md) != 0 || md != 0) {
        if (fan_set_mode(i, 0) != 0)
            fprintf(stderr, "fanctl: fan%d refused to release (0x%02x)\n",
                    i, g_last_smc_result);
    }
    cmd_rpm[i] = -1;
    g_last_cmd[i] = -1;
    g_stall[i] = 0;            // a fan nobody is commanding cannot be failing to reach a target
    g_armed_ticks[i] = 0;      // and a re-arm gets the full spin-up grace again
}

/// `min_duty_pct` is a floor under EVERY mode, including an explicit constant.
/// That is deliberate — it is what keeps a manual speed from being worse than
/// no daemon at all — but silently commanding 2574 rpm when the config says
/// 1500 is not. Said once at startup and once per reload, per fan.
static void warn_constant_below_floor(const config_t *c) {
    for (int i = 0; i < g_nfan; i++) {
        const fanconf_t *f = fan_conf(c, i);
        // rpm <= 0 is refused by config_load and released at runtime, so
        // promising a floor for it would contradict the line above it.
        if (f->mode != FAN_CONSTANT || f->rpm <= 0) continue;
        double span = g_fan[i].mx - g_fan[i].mn;
        double floor_rpm = g_fan[i].mn + f->min_duty_pct / 100.0 * span;
        if (f->rpm >= floor_rpm) continue;
        fprintf(stderr, "fanctl: fan%d constant %.0f rpm is below the "
                        "min_duty_pct %.0f%% floor (%.0f rpm); it will hold "
                        "%.0f\n", i, f->rpm, f->min_duty_pct, floor_rpm, floor_rpm);
    }
    fflush(stderr);
}

static void step_aside(int *armed, double *cmd_rpm) {
    for (int i = 0; i < g_nfan; i++) step_aside_one(i, cmd_rpm);
    // Every fan is back on auto, so the diagnostic flag has no more work to do.
    // Not in step_aside_one: that releases ONE fan, and dropping the flag while
    // another is still held in manual is how a fan gets stranded.
    fans_relock();
    *armed = 0;
    for (int i = 0; i < MAX_FANS; i++) { cmd_rpm[i] = -1; g_last_cmd[i] = -1; }
}

// Last-resort cleanup for every abnormal exit after the fans are known.
static void release_and_warn(void) {
    if (g_nfan == 0 || geteuid() != 0) return;
    int bad = release_all();
    if (bad) fprintf(stderr, "fanctl: WARNING %d fan(s) still in manual mode\n", bad);
}

// ------------------------------------------------------------------ daemon

// /var/run itself is root:daemon and group-writable on macOS, so a non-root
// account in gid 1 could plant a symlink or FIFO where the root daemon reads.
// Keep state in a root-only subdirectory and still refuse anything that is not
// a plain root-owned file.
#define STATE_DIR   "/var/run/fanctl"
#define PRECOOL_NAME "precool"
#define STANDBY_NAME "standby"
#define PID_NAME     "pid"
#define CONFIG_PATH  "/etc/fanctl.json"

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_reload = 0;
static void on_signal(int sig) {
    if (sig == SIGUSR1) g_reload = 1;
    else g_stop = 1;
}

static int g_statedir = -1;

// Pin the state directory by descriptor and never touch it by path again.
// Validating once and re-opening by path each tick is a TOCTOU: /var/run is
// root:daemon drwxrwxr-x with no sticky bit, so any non-root member of gid 1
// (postgres, on this machine) can rename the whole directory away between the
// check and the use. O_NOFOLLOW only protects the final component, so a swapped
// *directory* symlink would be followed. A rename cannot redirect an open fd.
static int state_dir_open(int create) {
    if (g_statedir >= 0) return g_statedir;
    if (create && mkdir(STATE_DIR, 0700) != 0 && errno != EEXIST) return -1;
    int fd = open(STATE_DIR, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != 0 ||
        (st.st_mode & (S_IWGRP | S_IWOTH))) {
        close(fd);
        return -1;
    }
    g_statedir = fd;
    return fd;
}

static int state_dir_ready(void) {
    if (state_dir_open(1) < 0) {
        fprintf(stderr, "fanctl: %s is not a usable root-only directory\n", STATE_DIR);
        return -1;
    }
    return 0;
}

// Keep the log bounded without newsyslog.
//
// install.sh deliberately ships no newsyslog rule, and the reason is sound:
// launchd hands us StandardOutPath as fd 1, so a rename would leave us writing
// to an unlinked inode and the visible log permanently empty. That objection
// does not apply to truncating the descriptor we already hold — same inode, so
// a reader with the file open sees the change instead of being orphaned.
//
// It was needed: measured 763 KB/day on this machine (22 MB/month, 270 MB/year).
// install.sh's estimate of ~700 lines/day assumed a quiet machine; a machine
// whose duty actually moves logs far more.
//
// Keeps the newer half rather than emptying the file, mirroring HistoryLog —
// a log that vanishes at the moment it grew interesting is not much better
// than one that eats the disk.
#define LOG_MAX_BYTES (4L * 1024 * 1024)

static void log_trim_if_huge(void) {
    // BEFORE the fstat, not after: anything still sitting in stdio's buffer is
    // absent from st_size and from the tail read below, but would be flushed to
    // the old offset and then destroyed by the ftruncate. Every printf here
    // flushes itself, so the buffer should already be empty — this enforces that
    // rather than relying on it.
    fflush(stdout);

    struct stat st;
    // Not a regular file when run by hand from a terminal or through a pipe.
    if (fstat(1, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < LOG_MAX_BYTES) return;

    // launchd opens StandardOutPath write-only, so the tail has to be read back
    // through a second descriptor. F_GETPATH is how we learn where that is
    // without duplicating the plist's path here.
    char path[MAXPATHLEN];
    if (fcntl(1, F_GETPATH, path) != 0) return;
    int rd = open(path, O_RDONLY | O_NOFOLLOW);
    if (rd < 0) return;

    // F_GETPATH reverse-resolves through a name cache, so it can hand back a
    // path that no longer names this file — and O_NOFOLLOW only rejects a final
    // symlink, which says nothing about identity. Splicing some other file's
    // tail into the log is not a failure worth risking for a cosmetic feature.
    struct stat opened;
    if (fstat(rd, &opened) != 0
        || opened.st_dev != st.st_dev || opened.st_ino != st.st_ino) {
        close(rd);
        return;
    }

    off_t half = st.st_size / 2;
    size_t n = (size_t)(st.st_size - half);
    char *buf = malloc(n);
    if (!buf) { close(rd); return; }
    ssize_t got = pread(rd, buf, n, half);
    close(rd);
    // A SHORT read must abort, not proceed. Keeping [half, half+got) and
    // truncating the rest would discard the NEWEST records — the exact opposite
    // of the intent — while still reporting success. Signals here are installed
    // without SA_RESTART, so EINTR on a multi-megabyte transfer is reachable.
    if (got != (ssize_t)n) { free(buf); return; }

    // Resume at the first whole line so the retained head is not half a record.
    char *nl = memchr(buf, '\n', (size_t)got);
    char *keep = nl ? nl + 1 : buf;
    size_t keeplen = (size_t)got - (size_t)(keep - buf);

    if (ftruncate(1, 0) == 0) {
        // No-op under O_APPEND, required without it: otherwise the next write
        // lands at the old offset and leaves a multi-megabyte sparse hole.
        //
        // As installed both fd 1 and fd 2 are separate O_APPEND descriptions on
        // this same path (see the plist), so stderr keeps appending correctly
        // after the truncation. Under `fanctl run > f 2> f` neither is O_APPEND
        // and fd 2 would punch a hole on its next write — not a configuration
        // launchd ever produces, but not one this function can repair either.
        lseek(1, 0, SEEK_SET);
        ssize_t w = keeplen ? write(1, keep, keeplen) : 0;
        if (w != (ssize_t)keeplen)
            fprintf(stderr, "fanctl: log trim wrote %zd of %zu bytes\n", w, keeplen);
        else
            printf("fanctl: log passed %ldMB, kept the newer half\n",
                   (long)(LOG_MAX_BYTES / (1024 * 1024)));
        fflush(stdout);
        fflush(stderr);
    }
    free(buf);
}

static double g_precool_pct = -1;   // duty requested by the active precool, -1 = use config

/// Reads a deadline file from the root-only state directory. `pct_out`, when
/// given, receives an optional second field and is set to -1 when absent.
///
/// Shared by precool and standby because they are the same record with opposite
/// meanings — hold a floor until T, and hold OFF until T.
static time_t read_deadline(const char *name, double *pct_out) {
    if (pct_out) *pct_out = -1;
    // O_NOFOLLOW defeats symlink redirection; O_NONBLOCK stops a planted FIFO
    // from wedging the control loop; the fstat rejects anything not a plain
    // root-owned file.
    int dir = state_dir_open(0);
    if (dir < 0) return 0;
    int fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0) { close(fd); return 0; }

    char buf[32] = {0};
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return 0;

    errno = 0;
    char *end = NULL;
    long long v = strtoll(buf, &end, 10);
    if (errno || end == buf || v <= 0) return 0;
    if (pct_out && *end == ' ') {
        char *p2 = NULL;
        double pct = strtod(end + 1, &p2);
        if (p2 != end + 1 && isfinite(pct) && pct >= 0 && pct <= 100) *pct_out = pct;
    }
    // A deadline more than a day out is a bug or a hijack attempt, not a request.
    if (v > (long long)time(NULL) + 86400) return 0;
    return (time_t)v;
}

static time_t precool_until(void) { return read_deadline(PRECOOL_NAME, &g_precool_pct); }

/// The inverse of precool: stay released until this deadline, whatever the
/// curve says.
///
/// It exists for the benchmarks. They needed "behave as if fanctl were not
/// installed" and the only way to express that was to overwrite the persistent
/// config with a curve whose foot sits above any reachable temperature. That
/// sentinel is model-specific (108C is unreachable on THIS machine), invisible
/// (nothing in the UI says "your daemon is configured never to act"), and
/// DESTRUCTIVE — a killed run leaves it installed, which really did leave this
/// machine sitting out an 83C workload with fan control effectively off.
///
/// A deadline in a state file has none of those problems. It is model-agnostic,
/// it is visible in `fanctl status`, it touches no configuration, and it expires
/// on its own — SIGKILL cannot leave it stuck. Standing down is also the safe
/// direction: the worst case is the machine behaving exactly as it would if this
/// program were not installed.
static time_t standby_until(void) { return read_deadline(STANDBY_NAME, NULL); }

/// Constants that follow from the config. Computed in one place because the
/// control loop needs them both at start-up and again after every reload, and
/// the two sites are forty lines apart — they were copied verbatim, including
/// the non-obvious `+ 3999` round-up.
typedef struct {
    int    heartbeat;   // ticks between periodic log lines (~2 minutes)
    double max_step;    // rpm a fan may move in one poll
    time_t max_gap;     // seconds of wall-clock silence that counts as a sleep
    int    settle_ticks; // ticks a released fan must coast before it is macOS's
} derived_t;

/// Everything the control law remembers between samples. Grouped so the two
/// reset sites cannot be half-right: the gap path clears all of it, the reload
/// path deliberately keeps `ema` (the thermal state did not change, only the
/// policy). As four loose locals a reader had to check each variable at each
/// site to work out which omissions were intentional.
typedef struct {
    double ema;        // smoothed hot spot; -1 = no history yet
    double held_pct;   // curve output after hysteresis (never includes precool)
    double held_temp;  // ema when held_pct was last raised
    int    forced;     // latched force-max override
} control_t;

/// Advances the control law by one sample and returns the duty to command, 0
/// meaning "step aside". Pure: it touches no hardware, reads no clock, and
/// prints nothing — everything it needs is the sample, the config and its own
/// four fields. `precool_floor` is the duty an active precool is asking for or
/// -1 for none, because resolving that needs the state file, and `on_batt` for
/// the same reason; both stay at the call site.
///
/// simulate.py's Sim.tick mirrors THIS FUNCTION. That contract used to be
/// against a region of the loop body, with nothing to point at — which is how
/// the mirror came to run precool at 55% while the daemon ran 70%.
///
/// The four adjustments below are applied in an order that is load-bearing:
/// precool raises the curve's output, min_duty raises that, and force_max
/// overrides both. So `precool 10m 20` really does come out at min_duty, and a
/// force_max tick really does reach 100% whatever the floors said.
static double control_step(control_t *s, const config_t *c, const fanconf_t *f,
                           double t, int on_batt, double precool_floor,
                           double stock_floor) {
    if (s->ema < 0) s->ema = t;
    else s->ema += (t > s->ema ? c->ema_alpha_up : c->ema_alpha_down) * (t - s->ema);

    // Hysteresis state tracks the curve only. Raise at once; lower only once
    // the peak that set the current duty has decayed by hysteresis_c.
    double want = (on_batt && f->ncurve_batt >= 2)
                ? curve_pct_of(f->curve_batt, f->ncurve_batt, s->ema)
                : curve_pct(f, s->ema);
    if (want > s->held_pct)                           { s->held_pct = want; s->held_temp = s->ema; }
    else if (s->ema < s->held_temp - c->hysteresis_c) { s->held_pct = want; s->held_temp = s->ema; }

    // External floors apply to the output, never to the state above.
    double duty = s->held_pct;
    if (precool_floor >= 0 && duty < precool_floor) duty = precool_floor;

    // Never command less than stock once armed. The MEASURED floor wins when we
    // have one: min_duty_pct is a config number, and its 30% default was derived
    // from one machine's fans. On hardware whose stock hold is higher than that,
    // the configured floor sits BELOW stock and arming reduces airflow — the one
    // outcome this floor exists to prevent, reachable through a config that
    // looked perfectly deliberate. A measurement of this machine outranks a
    // default from another one.
    double floor_pct = f->min_duty_pct;
    if (stock_floor > floor_pct) floor_pct = stock_floor;
    if (duty > 0 && duty < floor_pct) duty = floor_pct;

    // Hard override: above this, ignore the curve and go to maximum. Checked on
    // the raw reading as well as the smoothed one, because a load oscillating
    // either side of the threshold would keep the average below it forever.
    // This never releases — see force_max_above_c for why handing back at the
    // hottest moment was the wrong instinct.
    if (t >= f->force_max_above_c || s->ema >= f->force_max_above_c) s->forced = 1;
    else if (s->ema < f->force_max_above_c - c->hysteresis_c) s->forced = 0;
    if (s->forced) duty = 100.0;

    return duty;
}

static derived_t derive(const config_t *c) {
    derived_t d;
    d.heartbeat = (120000 / c->poll_ms) < 1 ? 1 : (120000 / c->poll_ms);
    d.max_step  = c->ramp_rpm_per_s * (c->poll_ms / 1000.0);
    // ceil(3 polls) PLUS 3 seconds of slack — the +3999 is +3000 grace and +999
    // round-up in one constant. Plain integer division gave a 2s threshold at
    // short poll intervals, which ordinary scheduling delays trip. At the
    // default 2000ms this is 9s, not 6.
    d.max_gap   = (time_t)((3L * c->poll_ms + 3999) / 1000);
    // A fan handed back coasts to what macOS wants; measured on this machine, a
    // full 0 -> 5779 recovery takes ~14s. Sampling inside that window would
    // record OUR last command and call it Apple's, which is worse than having no
    // baseline at all — it would be a wrong one, believed.
    d.settle_ticks = (int)((20000 + c->poll_ms - 1) / c->poll_ms);
    if (d.settle_ticks < 1) d.settle_ticks = 1;
    return d;
}

static int cmd_run(config_t *c, const char *cfg_path) {
    if (geteuid() != 0) { fprintf(stderr, "fanctl run: must be root\n"); return 1; }
    // Reachable when a predecessor left a bad state dir behind — exactly when
    // fans may still be pinned, so this exit must release like every other.
    if (state_dir_ready() != 0) { release_and_warn(); return 1; }

    // Terminating signals fall through to the release at the bottom of the loop.
    struct sigaction sa = {0};
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT,  &sa, NULL);
    sigaction(SIGHUP,  &sa, NULL);      // stop: closing a terminal must release
    sigaction(SIGUSR1, &sa, NULL);      // reload

    // Published so `fanctl apply` can nudge us without going through launchd.
    {
        char pidbuf[32];
        int pn = snprintf(pidbuf, sizeof pidbuf, "%ld\n", (long)getpid());
        int pfd = openat(g_statedir, PID_NAME, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
        if (pfd >= 0) { (void)!write(pfd, pidbuf, (size_t)pn); close(pfd); }
    }

    // `cmd_status` was taught not to quote a curve beside `conf0 constant 3000
    // rpm`; these two log sites were not. `%d sensor(s)` is fan 0's count, so it
    // is qualified too when the fans have different lists.
    printf("fanctl: %d fan(s), %d sensor(s)%s, poll %dms, %s\n",
           g_nfan, g_nsensor[0],
           c->fans_explicit ? "(fan0)" : "", c->poll_ms, mode_summary(c));
    warn_constant_below_floor(c);
    warn_blind_fans(c);
    warn_short_fan_array(c);
    for (int i = 0; i < g_nfan; i++)
        printf("  fan%d %s  %.0f..%.0f rpm\n", i, g_fan[i].key, g_fan[i].mn, g_fan[i].mx);
    fflush(stdout);

    derived_t d = derive(c);

    control_t ctl[MAX_FANS];
    for (int i = 0; i < MAX_FANS; i++) ctl[i] = (control_t){ .ema = -1 };
    int standing_by = 0;             // logged on the edge, not every tick
    double cmd_rpm[MAX_FANS];
    for (int i = 0; i < MAX_FANS; i++) { cmd_rpm[i] = -1; g_last_cmd[i] = -1; }

    // A predecessor killed with SIGKILL can leave fans pinned. Reclaim them
    // before the first decision, rather than depending on which branch it takes.
    release_all();
    // After discover_fans, because a bucket is only meaningful against the fan
    // range it was measured with, and after release_all so the first samples are
    // of macOS and not of whatever a dead predecessor left behind.
    stock_load(0);
    // -1 is "not measured", and static zero-init would have published 0.0 — a
    // confident claim that macOS runs this fan at its minimum.
    for (int i = 0; i < MAX_FANS; i++) { g_stock_now[i] = -1; g_stock_rpm_now[i] = -1; }
    int last_batt = -1;
    int armed = 0, ticks = 0, quiet_logged = 0, blackout_logged = 0, write_fails = 0;
    double last_logged = -1;
    double logged_duty[MAX_FANS] = {0};
    time_t last_tick = time(NULL);

    while (!g_stop) {
        if (g_reload) {
            g_reload = 0;
            config_t fresh;
            config_defaults(&fresh);
            // The path this daemon was started with, not the hardcoded one: a
            // `fanctl -c /tmp/experiment.json run` silently swapped itself to
            // /etc/fanctl.json on the first SIGUSR1 and announced "reloaded".
            if (config_load(&fresh, cfg_path) != 0) {
                fprintf(stderr, "fanctl: reload failed to read %s, keeping current config\n",
                        cfg_path);
                fflush(stderr);
                goto reload_done;
            }
            // Re-run discovery rather than carrying the old sensor list over.
            //
            // The old code kept the previous prefixes AND the previous nfan to
            // avoid a ~50ms block. Both were wrong once fans could differ:
            // config_load fills only fan[0..nfan-1], so forcing the OLD nfan
            // over the NEW array either ignored a fan the user just configured
            // (nfan pinned at 1, so fan_conf takes the "applies to every fan"
            // shortcut) or ran a fan on config_defaults' built-in curve
            // (nfan pinned at 2 after the user collapsed back to one policy).
            // Neither was visible: `status` re-parses the file and showed what
            // the user wrote. 50ms once, on an explicit apply, is not a cost
            // worth a class of silent divergence — and it makes a "sensors"
            // change take effect instead of printing a note telling you to
            // restart the daemon.
            char        prev_sensor[MAX_FANS][MAX_SENSORS][5];
            int         prev_nsensor[MAX_FANS], prev_alias[MAX_FANS];
            config_t    prev = *c;
            memcpy(prev_sensor, g_sensor, sizeof g_sensor);
            memcpy(prev_nsensor, g_nsensor, sizeof g_nsensor);
            memcpy(prev_alias, g_sensor_alias, sizeof g_sensor_alias);

            *c = fresh;
            // Same escape as startup: a config made of constant speeds needs no
            // sensor, so on a machine whose FourCCs are unknown the reload must
            // accept it. Without this, `apply` on such a machine reported
            // success, `status` re-parsed the file and showed the new speed, and
            // the fan held the old one for the life of the daemon.
            if (discover_sensors(c) != 0 && !any_sensorless_fan(c)) {
                // Nothing matched. Put back the config AND the sensor list that
                // were working; discover_sensors zeroes g_nsensor as it starts,
                // so without this the daemon would go blind and release.
                fprintf(stderr, "fanctl: reloaded config matches no sensor; "
                                "keeping the previous one\n");
                fflush(stderr);
                *c = prev;
                memcpy(g_sensor, prev_sensor, sizeof g_sensor);
                memcpy(g_nsensor, prev_nsensor, sizeof g_nsensor);
                memcpy(g_sensor_alias, prev_alias, sizeof g_sensor_alias);
                goto reload_done;
            }
            d = derive(c);
            // The hysteresis state is meaningless against a different curve:
            // held_temp gates every reduction, so keeping it makes a switch to a
            // quieter profile silently ineffective under sustained load. ema is
            // kept — the thermal state did not change, only the policy.
            for (int i = 0; i < MAX_FANS; i++) { ctl[i].held_pct = 0; ctl[i].held_temp = 0; }
            warn_constant_below_floor(c);
            warn_blind_fans(c);
            warn_short_fan_array(c);
            printf("fanctl: config reloaded, %s\n", mode_summary(c));
            fflush(stdout);
        reload_done: ;
        }
        // A large wall-clock jump means we slept (or the clock stepped). Stale
        // thermal state would otherwise drive the fans hard on a cold machine.
        time_t now = time(NULL);
        time_t gap = now - last_tick;
        if (gap < 0 || gap > d.max_gap) {
            // Any fan with history, not fan 0 — with fan 0 blind its ema is
            // permanently -1 and a wake was never announced at all.
            int had_state = 0;
            for (int i = 0; i < MAX_FANS; i++) if (ctl[i].ema >= 0) had_state = 1;
            if (had_state) { printf("fanctl: %llds gap, resetting control state\n", (long long)gap); fflush(stdout); }
            last_logged = -1;
            for (int i = 0; i < MAX_FANS; i++) ctl[i] = (control_t){ .ema = -1 };
            step_aside(&armed, cmd_rpm);
        }
        last_tick = now;
        ticks++;
        // Here, immediately after ticks++, and NOT further down beside the
        // periodic log line: everything below this point sits behind one of four
        // `continue`s, and at idle the loop takes one of them EVERY tick (the
        // curve's foot is 72C, this machine's median max-die is 67.4C, so
        // duty<=0 releases and continues). Placed there the trim never ran at
        // all — least of all on the blackout path, which is exactly when a
        // bounded log matters most.
        if ((ticks % d.heartbeat) == 0) log_trim_if_huge();

        // Stand down entirely until the deadline. Checked before anything else
        // reads a sensor, because the whole point is to behave as though this
        // program were not running. The control state is reset with it: resuming
        // with an ema from before an experiment would drive the fans off stale
        // heat. See standby_until().
        time_t sb = standby_until();
        if (sb > 0 && time(NULL) < sb) {
            if (!standing_by) {
                printf("fanctl: standby until %lld, handing the fans to macOS\n",
                       (long long)sb);
                fflush(stdout);
                standing_by = 1;
            }
            publish_state(0, c->precool_pct, sb);
            step_aside(&armed, cmd_rpm);
            // Standby is the ONE window in which this daemon can watch macOS
            // drive the fans at temperatures it would otherwise be holding them
            // at — the user has explicitly handed them back, so whatever happens
            // now IS stock. This branch continued before any observation ran,
            // which made stock_lookup's own comment ("it fills in from standby")
            // false: every user standby, and every minute of a calibration run,
            // was thrown away.
            for (int i = 0; i < g_nfan; i++) {
                char sw[5];
                stock_observe(i, hot_temp_of(i, sw), 1, d.settle_ticks);
            }
            for (int i = 0; i < MAX_FANS; i++) ctl[i] = (control_t){ .ema = -1 };
            last_logged = -1;
            usleep((useconds_t)c->poll_ms * 1000);
            continue;
        }
        if (standing_by) {
            printf("fanctl: standby over, resuming control\n");
            fflush(stdout);
            standing_by = 0;
        }

        // Per fan: its own sensors, its own temperature, its own duty. A blackout
        // is judged across all of them — if not one fan has a trustworthy
        // reading there is nothing to control from.
        char whichf[MAX_FANS][5];
        double tf[MAX_FANS];
        int any_sensor = 0;
        for (int i = 0; i < g_nfan; i++) {
            int a = g_sensor_alias[i];
            if (a < i) { tf[i] = tf[a]; memcpy(whichf[i], whichf[a], 5); }
            else {
                memcpy(whichf[i], "????", 5);
                tf[i] = hot_temp_of(i, whichf[i]);
            }
            // "Is there anything to act on", not "did some key read". An "off"
            // fan with a healthy sensor used to mask a curve fan going dark; a
            // constant fan needs no reading at all, only its force-max stop
            // does, so a blind machine must still hold the speed it was told.
            const fanconf_t *fc0 = fan_conf(c, i);
            if (fc0->mode == FAN_CONSTANT) { if (fc0->rpm > 0) any_sensor = 1; }
            else if (tf[i] >= 0 && fc0->mode != FAN_OFF) any_sensor = 1;
        }
        if (!any_sensor) {
            // "Released" is a STATE, not an absence. The mirror means "this
            // daemon is alive", and this is the branch where it is alive and
            // deliberately idle — every fan set to 交给系统, which is a
            // first-class choice in the fans pane, reaches here on every tick.
            //
            // Without this the daemon ran perfectly and wrote nothing, so
            // install-daemon.sh's liveness wait timed out and ROLLED BACK a
            // successful install: binary, plist and sudoers removed. /etc/
            // fanctl.json is not rewritten by an install, so the next attempt
            // did the same thing, forever, with no way out inside the GUI.
            //
            // stock is only recomputed on the control path below, so it must be
            // cleared here rather than left holding the previous tick's value.
            for (int i = 0; i < MAX_FANS; i++) { g_stock_now[i] = -1; g_stock_rpm_now[i] = -1; }
            g_arm_refused = 0;          // nothing is being attempted here
            publish_state(0, c->precool_pct, 0);
            // No trustworthy sensor: give the fans back and keep polling.
            step_aside(&armed, cmd_rpm);
            write_fails = 0;
            if (!blackout_logged || ticks % d.heartbeat == 0) {
                // Two different conditions. Every fan on "off" is a choice the
                // user made; saying "no valid sensor reading" about it blamed
                // the hardware for a setting, every heartbeat, forever.
                fprintf(stderr, any_fan_wants_control(c)
                        ? "fanctl: no valid sensor reading, released to auto\n"
                        : "fanctl: every fan is set to 交给系统; nothing to control\n");
                fflush(stderr);
                blackout_logged = 1;
            }
            // Or the resumption is invisible: ema survives the blackout, so the
            // duty comes back within the 2% trigger and the re-arm plus the ramp
            // from 0 rpm print nothing until the next heartbeat, up to 2 minutes.
            last_logged = -1;
            usleep((useconds_t)c->poll_ms * 1000);
            continue;
        }
        blackout_logged = 0;

        // A fan costs power and is more conspicuous away from a desk, so the
        // trade differs on battery. Re-read every tick: the answer changes at
        // exactly the moment the trade does.
        int batt = on_battery();
        if (batt != last_batt) {
            printf("fanctl: 电源 -> %s%s\n", batt ? "电池" : "外接电源",
                   (batt && any_batt_curve(c)) ? "(切换到电池曲线)" : "");
            fflush(stdout);
            last_batt = batt;
        }

        // The state file and the clock are read here, not inside control_step,
        // which is what keeps that function pure enough to test.
        time_t pc = precool_until();
        int precooling = (pc > 0 && now < pc);
        publish_state(precooling ? pc : 0,
                      g_precool_pct >= 0 ? g_precool_pct : c->precool_pct, 0);
        double precool_floor = precooling
            ? (g_precool_pct >= 0 ? g_precool_pct : c->precool_pct) : -1;

        double dutyf[MAX_FANS];
        int wants[MAX_FANS] = {0}, any_wants = 0;
        for (int i = 0; i < g_nfan; i++) {
            const fanconf_t *fc = fan_conf(c, i);
            // The control state is advanced for EVERY fan that has a reading,
            // whatever its mode. A fan left in "off" for half an hour used to
            // freeze its ema and its forced latch, so re-enabling it resumed
            // from the temperature of the load that ended long ago — commanding
            // maximum on an idle 45C machine for ~26s.
            // What macOS itself holds this fan at, at this temperature, measured
            // on THIS machine while it was released. -1 until there is enough
            // evidence, in which case only the configured floor applies.
            double srpm = -1;
            double sfloor = tf[i] >= 0 ? stock_lookup(i, tf[i], &srpm) : -1;
            g_stock_now[i] = sfloor;
            g_stock_rpm_now[i] = sfloor >= 0 ? srpm : -1;
            double curve_duty = tf[i] >= 0
                ? control_step(&ctl[i], c, fc, tf[i], batt, precool_floor, sfloor) : 0;

            if (fc->mode == FAN_OFF || (tf[i] < 0 && fc->mode != FAN_CONSTANT)) {
                dutyf[i] = 0;                 // explicitly handed back, or blind
                wants[i] = 0;
            } else if (fc->mode == FAN_CONSTANT) {
                // A fixed rpm, expressed as this fan's own duty so everything
                // downstream — ramp, floor, clamp — stays one code path.
                double span = g_fan[i].mx - g_fan[i].mn;
                dutyf[i] = span > 0 ? (fc->rpm - g_fan[i].mn) / span * 100.0 : 0;
                if (dutyf[i] < 0) dutyf[i] = 0;
                if (dutyf[i] > 100) dutyf[i] = 100;
                // Same floors as the curve path, in the same order, and applied
                // to the DUTY rather than only to the commanded rpm further
                // down: a constant below the floor otherwise had a target the
                // ramp could never reach, so `settled` stayed false and the
                // seized-fan detector never ran for that fan.
                if (precool_floor > dutyf[i]) dutyf[i] = precool_floor;
                // Same measured-beats-configured rule as the curve path. A
                // constant is a preference about airflow, not permission to
                // deliver less of it than macOS would.
                if (dutyf[i] < fc->min_duty_pct) dutyf[i] = fc->min_duty_pct;
                if (sfloor > dutyf[i]) dutyf[i] = sfloor;
                // The constant is a preference; this is a limit. Without it a
                // fan pinned at 1300 rpm sits there at 105C with macOS locked
                // out of compensating — the exact "hotter than not installing
                // this" failure min_duty_pct exists to prevent, reachable
                // through a config that looked deliberate. `forced` rather than
                // a bare comparison, so it inherits control_step's hysteresis
                // and its raw-reading check.
                // Only meaningful with a reading. warn_blind_fans says exactly
                // this: the speed is held, the safety stop is not available.
                if (tf[i] >= 0 && ctl[i].forced) dutyf[i] = 100;

                // NOT `dutyf > 0`: a constant equal to the fan's own minimum
                // works out to exactly 0% and would have been read as "hand
                // this fan back", which is the opposite of what was asked.
                wants[i] = fc->rpm > 0;
            } else {
                dutyf[i] = curve_duty;
                wants[i] = dutyf[i] > 0;
            }
            if (wants[i]) any_wants = 1;
        }

        // Record what macOS does with every fan we are NOT holding. This is the
        // whole acquisition path for the stock baseline — no burn-in, no user
        // action, no calibration step: on this machine the released state is the
        // normal state, so simply running is the measurement.
        for (int i = 0; i < g_nfan; i++)
            stock_observe(i, tf[i], !wants[i], d.settle_ticks);
        // /etc, so rarely. Ten minutes bounds the loss from a SIGKILL to ten
        // minutes of samples, against a file that only ever gains precision.
        if (ticks % (600000 / c->poll_ms ? 600000 / c->poll_ms : 300) == 0) stock_save();
        // Cheap stat, once a minute, so a calibration run shows up in the UI
        // while it is still the thing the user is looking at.
        if (ticks % (60000 / c->poll_ms ? 60000 / c->poll_ms : 30) == 0) stock_refresh();

        // Duty 0 means step aside, not "minimum RPM" — macOS idles these fans at
        // 0 rpm, which manual mode cannot express. Per fan now: one fan can be
        // released while another is held.
        if (!any_wants) {
            step_aside(&armed, cmd_rpm);
            write_fails = 0;
            if (!quiet_logged || ticks % d.heartbeat == 0) {
                // The hottest fan that HAS a reading. Keyed on fan 0 this
                // printed "-1.0C (????) ema -1.0" forever whenever fan 0 was
                // the one whose sensors were misconfigured.
                int r = -1;
                for (int i = 0; i < g_nfan; i++)
                    if (tf[i] >= 0 && (r < 0 || tf[i] > tf[r])) r = i;
                if (r < 0) printf("no sensor -> released to auto\n");
                else printf("%.1fC (%s) ema %.1f -> released to auto\n",
                            tf[r], whichf[r], ctl[r].ema);
                fflush(stdout);
                quiet_logged = 1;
                last_logged = -1;
            }
            usleep((useconds_t)c->poll_ms * 1000);
            continue;
        }
        for (int i = 0; i < g_nfan; i++) if (!wants[i]) step_aside_one(i, cmd_rpm);
        quiet_logged = 0;

        // Re-arm if the SMC dropped back to auto; this happens across sleep. A
        // failed mode read is treated as "needs arming" rather than fail-open.
        // The hardware moved under us, so last tick's command is no longer
        // something to verify against — the system controller rewrote F<i>Tg
        // while the fan was in auto.
        // A released fan is in auto deliberately; reading it as "dropped out of
        // manual" would re-arm the whole set every tick and permanently disable
        // verification, so only the fans being commanded are scanned.
        int need_arm[MAX_FANS] = {0};
        for (int i = 0; i < g_nfan; i++) {
            if (!wants[i]) continue;
            uint8_t md = 0;
            if (fan_mode(i, &md) != 0 || md != 1) {
                need_arm[i] = 1;
                armed = 0;
                // The command is VOID when the hardware dropped out from under
                // it, not merely unverifiable. Leaving cmd_rpm at last tick's
                // value made `settled` true on the very next tick — no ramp, so
                // no grace — while the fan spends ~9s at 0 rpm restarting, and
                // both healthy fans were reported as hardware failures. Every
                // DELIBERATE release already does this via step_aside_one; only
                // the involuntary "found in auto" path did not. Reseeding from
                // the real speed at the ramp below is what supplies the grace.
                cmd_rpm[i] = -1;
                g_armed_ticks[i] = 0;
                // Only THIS fan's last command is void. The system controller
                // rewrites F<i>Tg for the fan that is in auto, not for one that
                // stayed in manual — clearing all of them skipped the healthy
                // fan's verification for no reason, on every tick where the
                // other fan was cycling in and out of the curve's foot.
                g_last_cmd[i] = -1;
            }
        }

        // Verify BEFORE issuing this tick's writes. Checking afterwards happens
        // to work only because a read (~220us) beats the SMC's ~50ms apply
        // latency by ~150x, so the read still returns the settled previous
        // value. That is an undocumented timing margin, and if it ever shrank
        // the check would fail on every ramping tick — when |cmd - last| can
        // reach max_step, far above the 50 rpm tolerance. Verifying first makes
        // the read a full poll interval after the write it examines.
        int mismatch = 0, refused = 0;
        for (int i = 0; i < g_nfan; i++) {
            if (g_last_cmd[i] < 0) continue;
            float tg = -1;                       // a failed read must count as a mismatch,
            fan_target(i, &tg);                  // not silently disable verification
            if (fabs(tg - g_last_cmd[i]) > 50.0) {
                fprintf(stderr, "fanctl: fan%d target not holding (wrote %.0f, reads %.0f)\n",
                        i, g_last_cmd[i], tg);
                mismatch++;
            }
        }

        for (int i = 0; i < g_nfan; i++) {
            if (!wants[i]) continue;                    // released above
            double target = g_fan[i].mn + (dutyf[i] / 100.0) * (g_fan[i].mx - g_fan[i].mn);
            if (cmd_rpm[i] < 0) {
                float ac;
                cmd_rpm[i] = (fan_actual(i, &ac) == 0 && ac >= 0) ? ac : g_fan[i].mn;
            }
            double lo = cmd_rpm[i] - d.max_step, hi = cmd_rpm[i] + d.max_step;
            cmd_rpm[i] = target < lo ? lo : (target > hi ? hi : target);
            // The ramp must not undercut min_duty_pct. macOS stops these fans
            // when idle, so cmd_rpm seeds from an actual of 0 and the limiter
            // would spend several ticks commanding the minimum -- below stock,
            // in manual, which is exactly what min_duty_pct exists to prevent.
            // Observed live: "ema 72.2 -> 30%  fan0 1200" where 30% is 2574 rpm.
            // Stepping straight to the floor on arming is correct; stock makes
            // the same step.
            //
            // The floor is max(config, MEASURED), the same rule control_step
            // applies — recomputing it from min_duty_pct alone undercut the
            // number that function had just produced. With the 最低转速 slider
            // at 10% and stock measured at 24.4%, the first two ticks after
            // arming commanded 1658 and 2258 rpm against a floor of 2317: below
            // stock, in manual, where macOS cannot compensate. g_stock_now[i] is
            // this tick's value from the loop above, or -1 when unmeasured.
            double floor_pct = fan_conf(c, i)->min_duty_pct;
            if (g_stock_now[i] > floor_pct) floor_pct = g_stock_now[i];
            double floor_rpm = g_fan[i].mn
                             + (floor_pct / 100.0)
                               * (g_fan[i].mx - g_fan[i].mn);
            if (cmd_rpm[i] < floor_rpm) cmd_rpm[i] = floor_rpm;
            cmd_rpm[i] = fan_clamp(i, cmd_rpm[i]);

            // "Commanded but not achieved" is the one failure this daemon cannot
            // otherwise detect, and since nothing hands back on temperature any
            // more it is the last uncovered mode: a seized or dead fan would be
            // held in manual, cooling nothing, forever. Only judged once the ramp
            // has settled (cmd == target), or a normal spin-up would trip it.
            float ac;
            // Per fan, not the global `armed`: that flag goes to 0 whenever ANY
            // fan is found in auto, so a second fan crossing its release
            // threshold reset the seized-fan counter every tick and the warning
            // — the last uncovered failure mode — could never reach 5.
            int settled = !need_arm[i] && g_last_cmd[i] >= 0
                        && fabs(cmd_rpm[i] - target) < 1.0;
            // A fan that has only just been taken over has not had time to
            // reach anything. `settled` alone does not imply that: cmd_rpm
            // SEEDS from the current reading, so a daemon restarting while the
            // previous session's fans are still coasting seeds near the target
            // and is "settled" on its very first tick — skipping the ramp that
            // would otherwise supply the grace. macOS then parks the fans at 0
            // for ~10s, and both healthy fans were reported as hardware
            // failures on every `launchctl kickstart`.
            //
            // Measured on this machine: a full 0 -> 5779 recovery takes ~14s
            // (10s parked, then +4554 and +1148 rpm in successive 2s ticks).
            // 15 ticks is 30s at the default poll — twice the observed worst
            // case — after which a genuine failure is still reported within
            // another 10s by the 5-tick counter below.
            if (settled && ++g_armed_ticks[i] > 15
                && fan_actual(i, &ac) == 0 && ac >= 0
                && cmd_rpm[i] - ac > 800.0) {
                // Warn only. Releasing cannot un-seize a fan, and it would drag the
                // healthy one back to stock too, then re-arm next tick -- a permanent
                // oscillation, since write_fails is cleared on every clean tick and
                // the 3-strike exit would never trip. Rate-limited: once, then ~2min.
                if (++g_stall[i] == 5 || g_stall[i] % 60 == 0)
                    fprintf(stderr, "fanctl: fan%d not reaching target (%.0f rpm vs %.0f "
                                    "commanded) — check for obstruction or fan failure\n",
                            i, (double)ac, cmd_rpm[i]);
            } else {
                g_stall[i] = 0;
            }
        }

        // Arm BEFORE writing the target. This looks backwards — it risks a fan
        // sitting in manual against a stale target — but the opposite order does
        // not work on this hardware: while F<i>Md == 0 the system controller
        // rewrites F<i>Tg continuously, so a target written first is discarded
        // within ~50ms and the fan silently holds its old speed. Measured on
        // M1 Pro / macOS 27. Both writes are asynchronous with the same ~50ms
        // apply latency and are issued ~300us apart, so they land together; the
        // exposure window is bounded by that latency, not by the gap between
        // these loops. Any failure releases every fan below.
        int bad = mismatch;
        uint8_t first_fail = 0;
        if (!bad) {
            if (!armed) {
                for (int i = 0; i < g_nfan; i++) {
                    if (!wants[i] || !need_arm[i]) continue;
                    if (fan_set_mode(i, 1) != 0) {
                        // Only AFTER a plain refusal, and only when the flag
                        // exists. On an M1 this branch is never reached; on an
                        // M5 unlock_available() is false and it falls straight
                        // through to the refusal it would have reported anyway.
                        if (g_last_smc_result == 0x82 && fan_unlock_and_arm(i) == 0) continue;
                        if (!refused) first_fail = g_last_smc_result;
                        refused++;
                    }
                }
                if (!refused) armed = 1;
            }
            for (int i = 0; i < g_nfan; i++) {
                if (!wants[i]) continue;      // cmd_rpm is -1 here, not a speed
                if (fan_set_target(i, cmd_rpm[i]) != 0) {
                    if (!refused) first_fail = g_last_smc_result;
                    refused++;
                }
            }
        }
        bad += refused;
        // Published so the window can say "the firmware refused" instead of
        // showing the profile you picked over fans that never moved.
        g_arm_refused = refused ? first_fail : 0;
        if (refused) {
            uint8_t md = 0;
            // Fan 0 stands for the set: a firmware that locks one locks them
            // all, and this is a diagnostic, not a control decision.
            g_arm_mode = (g_nfan > 0 && fan_mode(0, &md) == 0) ? md : 0xFF;
        } else {
            g_arm_mode = 0;
        }
        for (int i = 0; i < g_nfan; i++) g_last_cmd[i] = bad ? -1 : cmd_rpm[i];

        if (bad) {
            // Never leave a half-armed set of fans behind.
            if (refused) {
                // Braces. Without them the second fprintf was outside the `if`
                // and printed "0 SMC write(s) refused" on the mismatch-only
                // path — a line stating a failure that had not happened, in the
                // log someone reads to find out what went wrong. clang's
                // -Wmisleading-indentation caught it.
                fprintf(stderr, "fanctl: fan mode reads %d%s\n", g_arm_mode,
                        g_arm_mode == 3 ? " (system — firmware holds the fans;"
                                          " manual control is not available)" : "");
                fprintf(stderr, "fanctl: %d SMC write(s) refused (first result 0x%02x)\n",
                        refused, first_fail);
            }
            if (mismatch) fprintf(stderr, "fanctl: %d target(s) overwritten by another writer\n", mismatch);
            fflush(stderr);
            step_aside(&armed, cmd_rpm);
            if (++write_fails >= 3) {
                fprintf(stderr, "fanctl: giving up after %d failed cycles\n", write_fails);
                release_and_warn();
                return 1;
            }
            usleep((useconds_t)c->poll_ms * 1000);
            continue;
        }
        write_fails = 0;

        // ANY fan moving is worth a line. Keyed on fan 0 alone, a config whose
        // fan 0 was off or constant froze the trigger forever, so the log went
        // quiet for two minutes at a stretch while the other fan ramped 30% to
        // 100%. Per fan, and the header names the fan being reported.
        int changed = last_logged < 0 || (ticks % d.heartbeat) == 0;
        for (int i = 0; !changed && i < g_nfan; i++)
            changed = fabs(dutyf[i] - logged_duty[i]) >= 2.0;
        if (changed) {
            // The hottest DRIVEN fan, not fan 0 — with fan 0 released the line
            // used to read "-1.0C (????) -> 0%" next to a fan at 5779 rpm.
            // A driven fan WITH a reading. A blind constant fan is driven but
            // has tf == -1, so keying on `wants` alone printed
            // "-1.0C (????) ema -1.0" next to a fan holding 3000 rpm.
            int lead = -1;
            for (int i = 0; i < g_nfan; i++)
                if (wants[i] && tf[i] >= 0 && (lead < 0 || tf[i] > tf[lead])) lead = i;
            if (lead < 0) printf("no sensor -> holding");
            else printf("%.1fC (%s) ema %.1f -> %.0f%%",
                        tf[lead], whichf[lead], ctl[lead].ema, dutyf[lead]);
            // -1 is the "released" sentinel, not a speed. It reached the log as
            // soon as one fan could be released while another was driven, which
            // is every tick on a machine with one constant fan.
            for (int i = 0; i < g_nfan; i++) {
                if (cmd_rpm[i] < 0) printf("  fan%d auto", i);
                else                printf("  fan%d %.0f", i, cmd_rpm[i]);
            }
            printf("%s\n", precooling ? "  [precool]" : "");
            fflush(stdout);
            last_logged = 0;      // only a "has logged once" marker now
            for (int i = 0; i < g_nfan; i++) logged_duty[i] = dutyf[i];
        }
        usleep((useconds_t)c->poll_ms * 1000);
    }

    // Whatever was learned this run, before anything else can fail. Every exit
    // from the loop reaches here, so a restart never starts from nothing.
    stock_save();
    // A daemon that exits mid-precool would otherwise leave a mirror claiming
    // the hold is still live until it went stale 30s later.
    publish_state(0, c->precool_pct, 0);
    printf("fanctl: stopping, restoring auto mode\n");
    fflush(stdout);
    release_and_warn();
    if (g_statedir >= 0) {
        // precool and pid are the daemon's own bookkeeping and go with it.
        // standby is USER INTENT with a deadline, so it deliberately survives:
        // it was being destroyed on a clean stop — any bootout, kickstart or
        // redeploy — while a 3-strike failure exit kept it, which is exactly
        // backwards. It still cannot get stuck; it expires on its own.
        unlinkat(g_statedir, PRECOOL_NAME, 0);
        unlinkat(g_statedir, PID_NAME, 0);
    }
    return 0;
}

// ----------------------------------------------------------------- one-shots

// ------------------------------------------------------------------ calibrate

static long parse_duration(const char *s);   // defined with the other verbs

// Which SMC keys are the temperature sensors this machine's fan curve should
// follow? There is no portable answer to look up.
//
// The Linux macsmc driver states it plainly: "The SMC firmware has no
// consistency between devices, even when they share an SoC. The FourCC keys
// used to access sensors are almost random", and "an M1 Mac mini will have
// different FourCCs for its CPU core temperature sensors to an M1 MacBook Pro."
// Its answer is a hand-maintained per-model table in the device tree. A table is
// a promise about hardware nobody has tested.
//
// The named-sensor route does not help either. IOHIDEventSystemClient exposes 64
// sensors with human-readable names and no root needed — but measured on this
// machine, under a load that moved the SMC die sensors +13C, the best of those
// 64 moved +2.8C. They are board and PMU sensors; a curve driven by them would
// barely react.
//
// So: measure. Sample every float key whose value is in a plausible temperature
// band, heat the machine, sample again. A die sensor and a board sensor are not
// subtly different — 19.8C against 0.6C here — and the separation needs no
// knowledge of what any key is called.

#define CALIB_MAX 512
#define CALIB_BAND_LO 1.0
#define CALIB_BAND_HI 125.0

/// `hot` is the peak seen under the CPU load, `gpu_hot` under the GPU load.
/// Both start at `idle`, so a phase that never runs simply reports no response
/// rather than a negative one.
typedef struct { char key[5]; double idle, hot, gpu_hot; } calib_t;

/// A trivially heavy dependent-FMA chain, same shape as burn_thread's. Compiled
/// at runtime so there is no .metallib to ship and no build-time dependency on
/// the Metal toolchain.
static const char *kGPUBurnSrc =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void burn(device float *out [[buffer(0)]],\n"
    "                 uint i [[thread_position_in_grid]]) {\n"
    "    float x = 1.0000001f, y = 0.9999999f;\n"
    "    for (int k = 0; k < 4096; k++) { x = fma(x, y, 1e-9f); y = fma(y, x, 1e-9f); }\n"
    "    out[i] = x + y;\n"
    "}\n";

static volatile int g_burn = 0;

static void *burn_thread(void *arg) {
    (void)arg;
    // Dependent FP chain: each result feeds the next, so the optimiser cannot
    // hoist it and the core cannot pipeline it away.
    volatile double sink = 0;
    double x = 1.0000001, y = 0.9999999;
    while (g_burn) {
        for (int i = 0; i < 100000; i++) { x = x * y + 1e-9; y = y * x + 1e-9; }
        sink = x + y;
    }
    (void)sink;
    return NULL;
}

/// Every float key whose value looks like a temperature. NO name filter: the
/// whole point is to avoid assuming this model's naming.
/// `first` seeds the table; otherwise the peak is folded into `hot` (phase 0)
/// or `gpu_hot` (phase 1).
/// The hottest in-band key seen by the last scan. calibrate runs BEFORE
/// discover_sensors — finding the sensors is its whole purpose — so hot_temp_of
/// is unavailable here and this is the only temperature there is.
static double g_calib_hot = -1;

static int calib_scan_phase(calib_t *out, int cap, int first, int phase) {
    keyinfo_t ki; uint8_t buf[32];
    double hottest = -1;
    if (smc_read_raw(s2k("#KEY"), &ki, buf) != 0) return -1;
    uint32_t total = ((uint32_t)buf[0] << 24) | ((uint32_t)buf[1] << 16) |
                     ((uint32_t)buf[2] << 8) | buf[3];
    int n = 0;
    // The bound applies to the FIRST pass only. On an update pass `n` used to
    // count every in-band key including ones that were not in the band at idle
    // — a power key in watts idling below 1W and rising above it is enough —
    // so the walk stopped early and the LAST keys in FourCC order never had
    // `hot` updated at all. Those are the lowercase families, one of which
    // (ftP*) this machine selects.
    for (uint32_t i = 0; i < total && (!first || n < cap); i++) {
        SMCParam in = {0}, o = {0};
        in.data8 = SMC_CMD_READ_INDEX; in.data32 = i;
        if (smc_call(&in, &o) != kIOReturnSuccess || o.result) continue;
        char name[5]; k2s(o.key, name);
        float v;
        if (smc_read_flt(name, &v) != 0) continue;
        // Positive form, so NaN is rejected. The negated version admitted it
        // (both comparisons are false for NaN), and a NaN response poisons the
        // family median, silently dropping a real die-sensor family. hot_temp()
        // has always used this form for the same reason.
        if (!(v > CALIB_BAND_LO && v < CALIB_BAND_HI)) continue;
        if (first) {
            memcpy(out[n].key, name, 5);
            out[n].idle = v;
            out[n].hot = v;
            out[n].gpu_hot = v;
            n++;
        } else {
            for (int j = 0; j < cap; j++)
                if (!strcmp(out[j].key, name)) {
                    double *slot = phase ? &out[j].gpu_hot : &out[j].hot;
                    if (v > *slot) *slot = v;
                    // "How hot is the machine" counts only keys that have
                    // actually MOVED. This SMC exposes constants inside the
                    // temperature band — MSLn and SBA* read exactly 110.0 at
                    // idle and exactly 110.0 at full load — and taking the max
                    // over everything made g_calib_hot 110C for the whole run,
                    // filing every stock observation into the top bucket while
                    // the die was at 85-96C. A key that does not respond to a
                    // burn is not reporting this machine's temperature.
                    if (v > out[j].idle + 1.0 && v > hottest) hottest = v;
                    n++;                       // matched keys only
                    break;
                }
        }
    }
    if (hottest > 0) g_calib_hot = hottest;
    return n;
}

/// One stock observation of every fan, for a caller that has ALREADY handed the
/// fans to macOS. That is calibrate, and calibrate is the only time this program
/// ever sees macOS driving these fans at the temperatures the daemon normally
/// arms at: above the curve's foot the daemon is holding them, so passive
/// observation can only ever learn the idle band. The burn is the measurement.
static void stock_observe_all(int settle) {
    for (int i = 0; i < g_nfan; i++) stock_observe(i, g_calib_hot, 1, settle);
}

static int calib_scan(calib_t *out, int cap, int first) {
    return calib_scan_phase(out, cap, first, 0);
}

/// Ranked on the LARGER of the two responses. Sorting on the CPU delta alone
/// buried exactly the keys the GPU phase was added to surface: a key that moved
/// +1C under the CPU burn and +18C under the GPU one sorted near the bottom of
/// 100+ candidates, so it appeared in neither the head nor the tail of the
/// table — printed nowhere, under a heading claiming to list the strongest.
static double calib_delta(const calib_t *c) {
    double a = c->hot - c->idle, b = c->gpu_hot - c->idle;
    return a > b ? a : b;
}

static int calib_cmp(const void *a, const void *b) {
    double da = calib_delta((const calib_t *)a);
    double db = calib_delta((const calib_t *)b);
    return da < db ? 1 : da > db ? -1 : 0;
}

/// Response statistics for one three-character family.
typedef struct { int members; double median, hottest; } fam_t;

static int dcmp(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y ? 1 : 0;
}

/// A family is judged by its MEDIAN response, not its minimum and not any single
/// member.
///
/// Not the minimum: Tp0 has 30 members and some of them sit on idle clusters
/// that barely move, so one quiet member vetoed the whole family — which is how
/// the first version of this selected nothing at all.
///
/// Not a single key either: ranking keys individually drops Tp0Q, which read 91C
/// at rest (the hottest key on the machine) and moved only +3.2C. hot_temp()
/// takes a MAX, so dropping whichever sensor is hottest at some moment is
/// exactly the failure that matters. Its family responds, so the family keeps it.
static fam_t family_stats_phase(const calib_t *c, int n, const char *pre, int phase) {
    fam_t f = { 0, 0, -1e9 };
    double r[CALIB_MAX];
    // Whatever length the caller gave, matching discover_sensors — a config may
    // legitimately say "Tg" or a full "Tp0Q", and a hardcoded 3 reported the
    // wrong family's statistics under the given label.
    size_t plen = strlen(pre);
    for (int i = 0; i < n; i++) {
        if (strncmp(c[i].key, pre, plen) != 0) continue;
        double hot = phase ? c[i].gpu_hot : c[i].hot;
        r[f.members++] = hot - c[i].idle;
        if (hot > f.hottest) f.hottest = hot;
    }
    if (f.members == 0) return f;
    qsort(r, (size_t)f.members, sizeof r[0], dcmp);
    f.median = f.members & 1 ? r[f.members / 2]
                             : (r[f.members / 2 - 1] + r[f.members / 2]) / 2;
    return f;
}

static fam_t family_stats(const calib_t *c, int n, const char *pre) {
    return family_stats_phase(c, n, pre, 0);
}

/// Runs a GPU compute load for `secs`, sampling the sensor table throughout.
///
/// Returns 0 if the load actually ran. A root LaunchDaemon has no window server
/// session, so `MTLCreateSystemDefaultDevice` may legitimately return nil —
/// that is reported and the phase is SKIPPED, never faked. Calibrating the GPU
/// families off a load that did not run would be worse than not offering it.
static int gpu_burn(long secs, calib_t *c, int n) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            fprintf(stderr, "  GPU:拿不到 Metal 设备(root 守护进程通常没有图形会话)\n");
            return -1;
        }
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(kGPUBurnSrc) options:nil error:&err];
        if (!lib) {
            fprintf(stderr, "  GPU:着色器编译失败:%s\n",
                    err.localizedDescription.UTF8String ?: "?");
            return -1;
        }
        id<MTLFunction> fn = [lib newFunctionWithName:@"burn"];
        id<MTLComputePipelineState> ps = fn
            ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        id<MTLCommandQueue> q = [dev newCommandQueue];
        // Private storage: nothing reads the result, and a shared buffer would
        // add pointless memory traffic to a test of the shader cores.
        id<MTLBuffer> buf = [dev newBufferWithLength:(1 << 20)
                                             options:MTLResourceStorageModePrivate];
        if (!ps || !q || !buf) {
            fprintf(stderr, "  GPU:无法建立计算管线\n");
            return -1;
        }

        printf("  GPU 负载(%s),%lds…\n", dev.name.UTF8String ?: "?", secs);
        fflush(stdout);

        NSUInteger threads = 1 << 18;
        NSUInteger tg = ps.maxTotalThreadsPerThreadgroup;
        time_t end = time(NULL) + secs, last = 0;
        while (time(NULL) < end) {
            // One command buffer per iteration, waited on: the GPU is busy for
            // its whole duration and the loop cannot run away and queue
            // thousands of buffers if a dispatch is faster than expected.
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:ps];
            [enc setBuffer:buf offset:0 atIndex:0];
            [enc dispatchThreads:MTLSizeMake(threads, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            time_t now = time(NULL);
            if (now != last) {                      // ~1Hz, independent of dispatch length
                last = now;
                calib_scan_phase(c, n, 0, 1);
                stock_observe_all(10);
                if ((end - now) % 10 == 0) { printf("."); fflush(stdout); }
            }
        }
        printf("\n");
        return 0;
    }
}

/// Remove a standby this process wrote. Idempotent; safe when none exists.
static void calib_clear_standby(void) {
    if (g_statedir >= 0) unlinkat(g_statedir, STANDBY_NAME, 0);
}

static void calib_sigint(int sig) {
    g_burn = 0;
    calib_clear_standby();
    release_all();
    _exit(sig == SIGINT ? 130 : 143);
}

static int cmd_calibrate(const config_t *c_cfg, const char *durArg) {
    long secs = durArg ? parse_duration(durArg) : 60;
    if (secs < 20 || secs > 600) {
        fprintf(stderr, "calibrate: 用 30s..10m 之间的时长(默认 60s)\n");
        return 1;
    }
    if (geteuid() != 0) { fprintf(stderr, "fanctl calibrate: must be root\n"); return 1; }

    calib_t *c = calloc(CALIB_MAX, sizeof *c);
    if (!c) return 1;
    // Merge rather than replace: the daemon's passive observation owns the idle
    // band, this run owns the hot one, and they are the same table.
    stock_load(0);

    // Ctrl-C during the burn must not leave the machine standing down. The
    // handler runs the same cleanup as every return path below.
    signal(SIGINT, calib_sigint);
    signal(SIGTERM, calib_sigint);
    // Closing the terminal during a calibrate run left the machine stood
    // down for the rest of the window, right after 100% on every core.
    signal(SIGHUP, calib_sigint);

    // The fans must NOT be held up during this, or the die never heats and the
    // separation collapses. Standby is exactly that request, and it expires by
    // itself if this process dies.
    // Aborted, not attempted. Three silent failure paths used to fall through
    // to the burn: the daemon would then keep cooling all the way through it,
    // the family medians would collapse below the 3.0C bar, and the run would
    // blame the user's load ("请在机器能真正升温的状态下重跑") — or, worse,
    // print a plausible "sensors" line calibrated under active cooling.
    // fanlab.py aborts on exactly this precondition; so does every other verb
    // here that needs the state dir.
    // The deadline must cover the WHOLE run. The flow is baseline (8s) + CPU
    // burn (secs) + cooldown (25s) + GPU burn (secs), plus ~0.1s per scan.
    // Sized at secs+60 — correct before the GPU phase existed — the daemon took
    // the fans back partway through it, and at `calibrate 10m` the entire GPU
    // phase ran AFTER the standby expired, measuring a machine that was being
    // actively cooled. Nothing said so: the Metal burn did run, so `gpu_ok` was
    // true and the "GPU 阶段没跑成" warning stayed silent.
    long window = 2 * secs + 120;
    int standby_ok = 0;
    if (state_dir_ready() == 0) {
        int fd = openat(g_statedir, STANDBY_NAME, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
        if (fd >= 0) {
            char b[32];
            int n = snprintf(b, sizeof b, "%lld\n", (long long)(time(NULL) + window));
            standby_ok = write(fd, b, (size_t)n) == n;
            close(fd);
        }
    }
    if (!standby_ok) {
        fprintf(stderr, "无法让守护进程停手(%s)—— 标定期间机器会被持续降温,"
                        "结果不可信,已中止\n", strerror(errno));
        free(c);
        return 1;
    }
    release_all();

    printf("标定中:先静置取基线…\n");
    fflush(stdout);
    sleep(8);
    int n = calib_scan(c, CALIB_MAX, 1);
    if (n <= 0) {
        fprintf(stderr, "找不到任何温度量程内的 float 键\n");
        calib_clear_standby(); free(c); return 1;
    }
    printf("  候选 %d 个键(全部 float 且读数在 %.0f..%.0f°C)\n",
           n, CALIB_BAND_LO, CALIB_BAND_HI);

    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 1) ncpu = 8;
    printf("  加载 %ld 线程,%lds…\n", ncpu, secs);
    fflush(stdout);

    g_burn = 1;
    pthread_t *th = calloc((size_t)ncpu, sizeof *th);
    if (!th) { calib_clear_standby(); free(c); return 1; }
    long started = 0;
    for (long i = 0; i < ncpu; i++)
        if (pthread_create(&th[i], NULL, burn_thread, NULL) == 0) started++;
    if (started == 0) {
        fprintf(stderr, "无法创建负载线程\n");
        g_burn = 0; free(th); calib_clear_standby(); free(c); return 1;
    }
    // Sample throughout rather than once at the end: the peak matters and a
    // single final reading can land in a dip.
    for (long s = 0; s < secs; s += 2) {
        sleep(2);
        calib_scan(c, n, 0);
        // 10 samples at 2s = the same 20s coast-down the daemon waits for.
        stock_observe_all(10);
        if (s % 10 == 0) { printf("."); fflush(stdout); }
    }
    g_burn = 0;
    for (long i = 0; i < started; i++) pthread_join(th[i], NULL);
    free(th);
    printf("\n");

    // Second phase. A CPU load says nothing about which families the GPU heats
    // — this tool used to print that caveat and leave the user to solve it by
    // hand. Cool first, or the GPU phase inherits the CPU phase's heat and
    // every family looks GPU-responsive.
    printf("  等待降温后再跑 GPU 负载…\n");
    fflush(stdout);
    sleep(25);
    int gpu_ok = gpu_burn(secs, c, n) == 0;
    if (!gpu_ok)
        fprintf(stderr, "  → 跳过 GPU 阶段;下面只有 CPU 的判定\n");
    printf("\n");

    qsort(c, (size_t)n, sizeof *c, calib_cmp);
    printf("响应最强的键          空闲     CPU 负载        GPU 负载\n");
    for (int i = 0; i < 8 && i < n; i++)
        printf("  %-5s %6.1f  %6.1f (%+5.1f)  %6.1f (%+5.1f)\n",
               c[i].key, c[i].idle, c[i].hot, c[i].hot - c[i].idle,
               c[i].gpu_hot, c[i].gpu_hot - c[i].idle);
    printf("  …\n");
    for (int i = (n > 3 ? n - 3 : 0); i < n; i++)
        printf("  %-5s %6.1f  %6.1f (%+5.1f)  %6.1f (%+5.1f)\n",
               c[i].key, c[i].idle, c[i].hot, c[i].hot - c[i].idle,
               c[i].gpu_hot, c[i].gpu_hot - c[i].idle);

    // Distinct three-character families, each judged once.
    char pre[CALIB_MAX][4]; int npre = 0;
    fam_t fs[CALIB_MAX], fg[CALIB_MAX];
    for (int i = 0; i < n; i++) {
        char p[4] = { c[i].key[0], c[i].key[1], c[i].key[2], 0 };
        int dup = 0;
        for (int j = 0; j < npre; j++) if (!strcmp(pre[j], p)) { dup = 1; break; }
        if (dup) continue;
        fam_t f = family_stats_phase(c, n, p, 0);
        if (f.members < 2) continue;             // a lone key is not a family
        strlcpy(pre[npre], p, 4);
        fg[npre] = family_stats_phase(c, n, p, 1);
        // The family is judged on whichever load moved it MORE. A GPU family
        // barely responds to a CPU burn and vice versa; taking only one would
        // reproduce the blind spot this phase was added to remove.
        if (gpu_ok && fg[npre].median > f.median) {
            f.median = fg[npre].median;
            if (fg[npre].hottest > f.hottest) f.hottest = fg[npre].hottest;
        }
        fs[npre++] = f;
    }

    // The bar is set by the best FAMILY MEDIAN, not by the best single key: one
    // key that happens to leave the plausible band mid-run produced a delta of
    // 100C+ and pushed a best-key threshold above everything real.
    double bestmed = 0, hottest_resp = 0;
    for (int i = 0; i < npre; i++) {
        if (fs[i].median > bestmed) bestmed = fs[i].median;
        if (fs[i].median >= 2.0 && fs[i].hottest > hottest_resp) hottest_resp = fs[i].hottest;
    }
    double need = bestmed * 0.5;
    if (need < 3.0) need = 3.0;

    printf("\n传感器族(按最热成员排序,前 12)\n");
    // Sort family indices by hottest, descending.
    int idx[CALIB_MAX];
    for (int i = 0; i < npre; i++) idx[i] = i;
    for (int i = 0; i < npre; i++)
        for (int j = i + 1; j < npre; j++)
            if (fs[idx[j]].hottest > fs[idx[i]].hottest) { int t2 = idx[i]; idx[i] = idx[j]; idx[j] = t2; }

    char chosen[8][8]; int nchosen = 0;
    for (int k = 0; k < npre; k++) {
        int i = idx[k];
        // Responsive, hot, and hot ENOUGH to ever be the maximum. A family more
        // than 20C below the hottest responsive one can never win a max(), so
        // reading it every 2 seconds would be pure cost.
        int resp = fs[i].median >= need;
        int hot  = fs[i].hottest >= 60.0;
        int wins = fs[i].hottest >= hottest_resp - 20.0;
        int ok = resp && hot && wins && nchosen < 4;
        if (k < 12 || ok)
            printf("  %s*  %2d 个成员   CPU %+5.1f°C  GPU %+5.1f°C  最热 %5.1f°C   %s\n",
                   pre[i], fs[i].members,
                   family_stats_phase(c, n, pre[i], 0).median,
                   gpu_ok ? fg[i].median : 0.0, fs[i].hottest,
                   ok ? "✓ 入选"
                      : !resp ? "✗ 响应不足(族内混杂)"
                      : !hot  ? "✗ 温度太低,不是 die"
                      : !wins ? "✗ 比最热的族低 20°C 以上,永远不会是最大值"
                              : "✗ 已取满 4 族");
        if (ok) strlcpy(chosen[nchosen++], pre[i], sizeof chosen[0]);
    }
    printf("\n  判据:中位响应 ≥ %.1f°C(= 最佳族中位 %.1f 的一半,下限 3.0),"
           "最热 ≥ 60°C,且在最热族的 20°C 以内\n", need, bestmed);

    if (nchosen == 0) {
        fprintf(stderr, "\n没有任何传感器族通过 —— 请在机器能真正升温的状态下重跑\n");
        calib_clear_standby(); free(c);
        return 1;
    }
    // Which of the currently configured families did this run NOT pick? Printing
    // the result as a ready-to-paste line without saying so invites silently
    // dropping a family the machine needs — this CPU-only load does not select
    // Tg0*, so pasting it verbatim would lose GPU coverage entirely.
    // The UNION over every fan. Auditing only fan 0's list meant that on a
    // per-fan config a CPU-only run reported "nothing dropped" while fan 1's
    // entire sensor binding was missing from the result.
    char configured[MAX_FANS * 8][8];
    int nconf = 0;
    for (int f = 0; f < (c_cfg->nfan > 0 ? c_cfg->nfan : 1); f++) {
        const fanconf_t *fc = fan_conf(c_cfg, f);
        for (int p = 0; p < fc->nprefix; p++) {
            int seen = 0;
            for (int q = 0; q < nconf; q++)
                if (strcmp(configured[q], fc->prefixes[p]) == 0) { seen = 1; break; }
            if (!seen && nconf < (int)(sizeof configured / sizeof configured[0]))
                strlcpy(configured[nconf++], fc->prefixes[p], sizeof configured[0]);
        }
    }

    int dropped = 0;
    for (int p = 0; p < nconf; p++) {
        int kept = 0;
        for (int i = 0; i < nchosen; i++)
            // The configured prefix's OWN length, matching parse_fan (1..7
            // characters) and family_stats_phase, which was fixed for exactly
            // this. A config saying "Tp" was reported as dropped by a run that
            // selected Tp0 — telling the user the result loses coverage it
            // strictly widens.
            if (strncmp(configured[p], chosen[i], strlen(configured[p])) == 0) {
                kept = 1; break;
            }
        if (kept) continue;
        if (!dropped++)
            printf("\n⚠ 当前配置里有本次未入选的族 —— 直接替换会丢掉它们:\n");
        fam_t f = family_stats(c, n, configured[p]);
        if (f.members == 0) {
            // Print no statistics: family_stats returns hottest = -1e9 for an
            // empty family and the old line rendered it as -1000000000.0°C.
            printf("   %s*  本机没有这一族\n", configured[p]);
            continue;
        }
        printf("   %s*  %d 个成员  中位响应 %+.1f°C  最热 %.1f°C  ",
               configured[p], f.members, f.median, f.hottest);
        if (f.members < 2)         printf("(只有一个成员,本工具不按单键判定)\n");
        else if (f.hottest < 60)   printf("(这次没热起来)\n");
        else                       printf("(响应不足以入选,但可能是别的负载才会热的部件)\n");
    }
    if (dropped)
        printf("   若不确定,把两边并起来 —— hot_temp 取最大值,多几族只是多花几毫秒。\n");

    printf("\n%s /etc/fanctl.json 的 \"sensors\":\n  \"sensors\": [",
           dropped ? "本次标定的结果,合并前请看上面的警告 ——" : "把这一行写进");
    for (int i = 0; i < nchosen; i++)
        printf("%s\"%s*\"", i ? ", " : "", chosen[i]);
    printf("],\n");
    // `apply` re-runs sensor discovery on the daemon's next tick, so the old
    // bootout/bootstrap dance is no longer needed — and telling people to do it
    // buried the one command that also validates what they pasted.
    printf("\n改完后用 apply 生效(它会校验配置并让守护进程重新发现传感器):\n");
    printf("  sudo /usr/local/libexec/fanctl apply < /etc/fanctl.json\n");
    if (c_cfg->fans_explicit)
        printf("\n注意:你的配置是每风扇独立的,顶层 \"sensors\" 会被每个 \"fans\" 条目\n"
               "里的同名键覆盖 —— 要改哪把风扇,就写进那一条里。\n");
    // A CPU load says nothing about the GPU. Saying so is the difference between
    // a calibration and a guess that happens to be right on this machine.
    if (!gpu_ok)
        printf("\n注意:GPU 阶段没跑成,所以只有被 CPU 加热的族会入选。若你的负载\n"
               "以 GPU 为主,请在图形会话下重跑,或手工加上对应的族。\n");
    // Persist the measurements, not just the paste-in line.
    //
    // Every family on this machine except the ~14 whose meaning is established
    // across Apple Silicon shows as a bare FourCC in the UI, because the keys
    // are per-model and undocumented — guessing a label is worse than none.
    // But this run just MEASURED what each family does under load, which is
    // exactly the information a person needs to choose one, and it was being
    // printed once and thrown away.
    //
    // /etc rather than /var/run: a calibration is a property of the machine and
    // must survive a reboot. 0644 so the menu bar app can read it; it contains
    // nothing but temperatures. hw.model is recorded so a report copied from
    // another Mac is detectable rather than silently believed.
    {
        const char *model = hw_model();
        char tmp[] = "/etc/fanctl.calib.json.XXXXXX";
        int fd = mkstemp(tmp);
        if (fd >= 0) {
            FILE *f = fdopen(fd, "w");
            if (f) {
                fprintf(f, "{\"updated\":%lld,\"model\":\"%s\",\"gpu_phase\":%s,\n"
                           " \"families\":[\n", (long long)time(NULL), model,
                        gpu_ok ? "true" : "false");
                for (int i = 0; i < npre; i++) {
                    int sel = 0;
                    for (int k = 0; k < nchosen; k++)
                        if (!strcmp(pre[i], chosen[k])) { sel = 1; break; }
                    fprintf(f, "  {\"prefix\":\"%s\",\"members\":%d,\"cpu\":%.1f,"
                               "\"gpu\":%.1f,\"hottest\":%.1f,\"chosen\":%s}%s\n",
                            pre[i], fs[i].members,
                            family_stats_phase(c, n, pre[i], 0).median,
                            gpu_ok ? fg[i].median : 0.0, fs[i].hottest,
                            sel ? "true" : "false", i + 1 < npre ? "," : "");
                }
                fprintf(f, " ]}\n");
                fchmod(fileno(f), 0644);
                int ok = fclose(f) == 0;
                if (!ok || rename(tmp, "/etc/fanctl.calib.json") != 0) unlink(tmp);
                else printf("\n标定结果已存到 /etc/fanctl.calib.json,设置界面会用它标注传感器。\n");
            } else { close(fd); unlink(tmp); }
        }
    }

    // What macOS did with the fans while all that heat was being made. This is
    // the only part of the run that could not have been gathered passively:
    // above the curve's foot the daemon holds the fans, so the band where a
    // "better than stock" claim actually gets made is invisible to it.
    stock_save();
    {
        int said = 0;
        for (int i = 0; i < g_nfan; i++) {
            double rpm = -1;
            double pct = stock_lookup(i, g_calib_hot, &rpm);
            if (pct < 0) continue;
            if (!said) { printf("\n原厂转速实测(负载下,macOS 自己控制):\n"); said = 1; }
            printf("  fan%d  %.0f rpm  (%.0f%% 量程)  @ ~%.0fC\n", i, rpm, pct, g_calib_hot);
        }
        if (said) printf("  设置界面的「macOS 原厂」参考线现在用的是这个数。\n");
    }

    // The machine has just been at 100% on every core; leaving it standing
    // down for the remaining ~50s of the window would be the worst possible
    // moment. Waiting for the deadline was never cleanup, only a timeout.
    calib_clear_standby();
    free(c);
    return 0;
}

static const char *mode_name(int m) {
    return m == FAN_CONSTANT ? "constant" : m == FAN_OFF ? "off" : "curve";
}

static int cmd_status(const config_t *c) {
    // The same warnings the daemon prints at startup. They used to reach stdout
    // of a launchd job and nowhere else, so a user driving this from the GUI
    // never saw that one of their fans had no sensor — or that a one-entry
    // "fans" array was steering both.
    warn_blind_fans(c);
    warn_short_fan_array(c);

    // One line per DISTINCT sensor list. Most machines give every fan the same
    // one, and printing it twice reads as two different things.
    for (int i = 0; i < g_nfan; i++) {
        if (g_sensor_alias[i] != i) continue;
        char which[5] = "????";
        double t = hot_temp_of(i, which);
        int shared = 1;
        for (int j = 0; j < g_nfan; j++) if (g_sensor_alias[j] != i) shared = 0;
        if (shared) printf("sensors  %d discovered", g_nsensor[i]);
        else        printf("sensors%d %d discovered", i, g_nsensor[i]);
        if (t >= 0) {
            printf(", hottest %s = %.1fC", which, t);
            // Only when a curve is what the fan follows, and only the curve
            // actually in force. `curve_pct` is hardcoded to the mains curve,
            // so on battery this quoted a duty the daemon was not commanding —
            // the same defect already fixed in mode_summary and in the widget's
            // published summary, missed here both times.
            // The DUTY moved to the per-fan conf line below. This loop is keyed
            // on the sensor list, and fans that share one collapse to a single
            // line — so a config giving each fan its own curve printed fan 0's
            // percentage, unindexed, as though it were the machine's.
        }
        printf("\n");
    }

    for (int i = 0; i < g_nfan; i++) {
        float ac = 0, tg = 0;
        uint8_t md = 0;
        fan_actual(i, &ac);
        char k[8]; snprintf(k, sizeof k, "%sTg", g_fan[i].key);
        smc_read_flt(k, &tg);
        fan_mode(i, &md);
        double span = g_fan[i].mx - g_fan[i].mn;
        const fanconf_t *fc = fan_conf(c, i);
        printf("conf%d    %s", i, mode_name(fc->mode));
        if (fc->mode == FAN_CONSTANT) printf(" %.0f rpm", fc->rpm);
        if (fc->mode == FAN_CURVE) {
            // This fan's own curve, on this fan's own sensors, on the curve
            // actually in force.
            char w[5] = "????";
            double t = hot_temp_of(i, w);
            if (t >= 0) {
                int on_batt = on_battery() && fc->ncurve_batt >= 2;
                double pct = on_batt ? curve_pct_of(fc->curve_batt, fc->ncurve_batt, t)
                                     : curve_pct(fc, t);
                printf("  %s %.1fC -> %.0f%%%s", w, t, pct, on_batt ? "(电池)" : "");
            }
        }
        printf("\n");
        // macOS stops these fans completely when idle, which is below the reported
        // minimum -- printing that as a negative percentage reads like a bug.
        // `fan%d` is the index a "fans" entry addresses. It is the position in
        // the list AFTER unusable fans are skipped, so on a machine where one
        // fails its probe it is not the SMC's own number — name both when they
        // differ, or the config addresses one fan while the log names another.
        char lbl[24];
        if (atoi(g_fan[i].key + 1) == i) snprintf(lbl, sizeof lbl, "fan%d    ", i);
        else snprintf(lbl, sizeof lbl, "fan%d(%s)", i, g_fan[i].key);
        if (ac < 1.0f)
            printf("%s stopped (target %.0f, range %.0f..%.0f)  mode=%s\n",
                   lbl, tg, g_fan[i].mn, g_fan[i].mx, md == 1 ? "MANUAL" : "auto");
        else
            printf("%s %.0f rpm (target %.0f, %.0f%% of %.0f..%.0f)  mode=%s\n",
                   lbl, ac, tg, span > 0 ? (ac - g_fan[i].mn) / span * 100.0 : 0.0,
                   g_fan[i].mn, g_fan[i].mx, md == 1 ? "MANUAL" : "auto");
    }

    time_t pc = precool_until();
    if (pc > 0 && time(NULL) < pc)
        printf("precool  active for another %llds\n", (long long)(pc - time(NULL)));
    else if (geteuid() != 0)
        printf("precool  unknown (state dir is root-only; run with sudo to see it)\n");
    // Reported, unlike the never-arm curve it replaces: a machine that is not
    // being controlled should say so rather than looking like one whose curve
    // simply has not engaged.
    time_t sb = standby_until();
    if (sb > 0 && time(NULL) < sb)
        printf("standby  ACTIVE for another %llds — macOS has the fans\n",
               (long long)(sb - time(NULL)));
    else if (geteuid() != 0)
        // The state dir is root-only, so an unprivileged status cannot tell
        // "no standby" from "cannot look". Saying nothing made a live standby
        // invisible to every caller that matters — including the menu bar app.
        printf("standby  unknown (state dir is root-only; run with sudo to see it)\n");
    return 0;
}

static int cmd_set(const char *arg) {
    // Argument checks come before the privilege check so a typo is reported
    // without needing sudo, and so they are testable unprivileged.
    errno = 0;
    char *end = NULL;
    double rpm = strtod(arg, &end);
    if (errno || end == arg || *end != '\0' || !isfinite(rpm)) {
        fprintf(stderr, "bad rpm '%s'\n", arg);
        return 1;
    }
    // Refuse rather than silently clamp: "set 300" meaning 3000 should not
    // quietly become the minimum.
    for (int i = 0; i < g_nfan; i++) {
        if (rpm < g_fan[i].mn || rpm > g_fan[i].mx) {
            fprintf(stderr, "rpm %.0f out of range for fan%d (%.0f..%.0f)\n",
                    rpm, i, g_fan[i].mn, g_fan[i].mx);
            return 1;
        }
    }
    if (geteuid() != 0) { fprintf(stderr, "fanctl set: must be root\n"); return 1; }

    // Arm first, then set the target: in auto mode the system controller
    // overwrites F<i>Tg within ~50ms, so the reverse order silently does
    // nothing. See the matching comment in cmd_run().
    // Capture the result byte at the FIRST refusal: a later successful write
    // overwrites g_last_smc_result with 0x00, the success code, which would
    // report a genuine 0x82/0x86 rejection as if nothing had gone wrong.
    int bad = 0;
    uint8_t first_fail = 0;
    for (int i = 0; i < g_nfan; i++)
        if (fan_set_mode(i, 1) != 0) { if (!bad) first_fail = g_last_smc_result; bad++; }
    if (!bad) for (int i = 0; i < g_nfan; i++)
        if (fan_set_target(i, rpm) != 0) { if (!bad) first_fail = g_last_smc_result; bad++; }
    if (bad) {
        fprintf(stderr, "fanctl set: %d SMC write(s) refused (first result 0x%02x)\n",
                bad, first_fail);
        release_and_warn();
        return 1;
    }

    // SMC writes land asynchronously — a read-back before ~50ms still returns
    // the old value — and can be silently overridden. Verify rather than trust.
    usleep(200000);
    for (int i = 0; i < g_nfan; i++) {
        float tg = -1;
        uint8_t md = 0;
        fan_target(i, &tg);
        fan_mode(i, &md);
        if (md != 1 || fabs(tg - rpm) > 50.0) {
            fprintf(stderr, "fan%d: command did not stick (mode=%u target=%.0f, wanted %.0f)\n",
                    i, md, tg, rpm);
            bad++;
        }
    }
    if (bad) { release_and_warn(); return 1; }

    for (int i = 0; i < g_nfan; i++) printf("fan%d -> %.0f rpm (manual, verified)\n", i, rpm);
    fprintf(stderr, "note: a running fanctl daemon will override this within one poll\n");
    return 0;
}

static int cmd_auto(void) {
    if (geteuid() != 0) { fprintf(stderr, "fanctl auto: must be root\n"); return 1; }
    if (state_dir_open(0) >= 0) {
        unlinkat(g_statedir, PRECOOL_NAME, 0);
        // `auto` is the documented escape hatch, so it cancels a standby too.
        // Without this a standby left behind by a killed benchmark made the
        // precool menu items silently inert with no way out from the GUI.
        unlinkat(g_statedir, STANDBY_NAME, 0);
    }
    int bad = release_all();
    if (bad) { fprintf(stderr, "%d fan(s) refused to release\n", bad); return 1; }
    printf("all fans -> auto\n");
    return 0;
}

// Accepts "90", "30s", "15m", "1h". Capped at 12h; precool is a nudge, not a lock.
static long parse_duration(const char *s) {
    errno = 0;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (errno || end == s || v <= 0) return -1;
    long mul = 1;
    if (*end == '\0' || !strcmp(end, "s")) mul = 1;
    else if (!strcmp(end, "m")) mul = 60;
    else if (!strcmp(end, "h")) mul = 3600;
    else return -1;
    if (v > 43200 / mul) return -1;
    return v * mul;
}

static int cmd_precool(const char *dur, const char *pctArg) {
    long secs = parse_duration(dur);
    if (secs < 0) { fprintf(stderr, "bad duration '%s' (use 30s, 15m, 1h; max 12h)\n", dur); return 1; }

    double pct = -1;
    if (pctArg) {
        errno = 0;
        char *end = NULL;
        pct = strtod(pctArg, &end);
        if (errno || end == pctArg || *end != '\0' || !isfinite(pct) || pct < 0 || pct > 100) {
            fprintf(stderr, "bad percentage '%s' (0-100)\n", pctArg);
            return 1;
        }
    }
    if (geteuid() != 0) { fprintf(stderr, "fanctl precool: must be root\n"); return 1; }
    if (state_dir_ready() != 0) return 1;

    // O_NOFOLLOW so a planted symlink cannot redirect this root-owned write.
    int fd = openat(g_statedir, PRECOOL_NAME, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0) {
        fprintf(stderr, "cannot write %s/%s: %s\n", STATE_DIR, PRECOOL_NAME, strerror(errno));
        return 1;
    }
    char buf[48];
    int n = pct >= 0
        ? snprintf(buf, sizeof buf, "%lld %.1f\n", (long long)(time(NULL) + secs), pct)
        : snprintf(buf, sizeof buf, "%lld\n", (long long)(time(NULL) + secs));
    int ok = (n > 0 && n < (int)sizeof buf && write(fd, buf, (size_t)n) == n);
    close(fd);
    if (!ok) { fprintf(stderr, "short write to %s/%s\n", STATE_DIR, PRECOOL_NAME); return 1; }
    if (pct >= 0) printf("precool for %lds at %.0f%%\n", secs, pct);
    else          printf("precool for %lds\n", secs);
    return 0;
}

/// Hand the fans to macOS until a deadline. `standby 0` cancels.
///
/// Unlike `auto`, this STICKS: `auto` releases once and the daemon re-arms two
/// seconds later from whatever curve is loaded, which is why the benchmarks
/// could not use it and reached for a never-arm curve instead.
static int cmd_standby(const char *dur) {
    long secs = parse_duration(dur);
    // "0" is not a duration parse_duration accepts, so cancellation is spelled
    // out rather than falling out of the arithmetic.
    int cancel = (strcmp(dur, "0") == 0);
    if (!cancel && secs < 0) {
        fprintf(stderr, "bad duration '%s' (use 30s, 15m, 1h; max 12h; 0 cancels)\n", dur);
        return 1;
    }
    if (geteuid() != 0) { fprintf(stderr, "fanctl standby: must be root\n"); return 1; }
    if (state_dir_ready() != 0) return 1;

    if (cancel) {
        unlinkat(g_statedir, STANDBY_NAME, 0);
        printf("standby cancelled\n");
        return 0;
    }
    int fd = openat(g_statedir, STANDBY_NAME, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0) {
        fprintf(stderr, "cannot write %s/%s: %s\n", STATE_DIR, STANDBY_NAME, strerror(errno));
        return 1;
    }
    char buf[32];
    int n = snprintf(buf, sizeof buf, "%lld\n", (long long)(time(NULL) + secs));
    int ok = (n > 0 && n < (int)sizeof buf && write(fd, buf, (size_t)n) == n);
    close(fd);
    if (!ok) { fprintf(stderr, "short write to %s/%s\n", STATE_DIR, STANDBY_NAME); return 1; }
    // Release immediately rather than waiting for the daemon's next tick, so a
    // caller that starts measuring at once is not measuring the tail of the
    // previous condition.
    release_all();
    printf("standby for %lds — fans handed to macOS\n", secs);
    return 0;
}

static int cmd_apply(void) {
    // A per-fan config carries one curve per fan, so the old 8 KB was no longer
    // comfortably above any config a human would write. Filling the buffer
    // exactly is the overflow signal — nothing here treats buf as a C string,
    // so no byte is reserved for a terminator.
    char buf[65536];
    size_t used = 0;
    ssize_t n = 0;
    while (used < sizeof buf && (n = read(STDIN_FILENO, buf + used, sizeof buf - used)) > 0)
        used += (size_t)n;
    if (n < 0) { fprintf(stderr, "read: %s\n", strerror(errno)); return 1; }
    if (used == 0) { fprintf(stderr, "no config on stdin\n"); return 1; }
    if (used == sizeof buf) { fprintf(stderr, "config too large\n"); return 1; }

    // Validate by parsing it the same way the daemon will. Warnings from
    // config_load go to stderr and reach the caller unchanged.
    char tmpl[] = "/tmp/fanctl-apply.XXXXXX";
    int tfd = mkstemp(tmpl);
    if (tfd < 0) { fprintf(stderr, "mkstemp: %s\n", strerror(errno)); return 1; }
    if (write(tfd, buf, used) != (ssize_t)used) { close(tfd); unlink(tmpl); return 1; }
    close(tfd);

    config_t probe;
    config_defaults(&probe);
    g_config_rejects = 0;
    int ok = config_load(&probe, tmpl) == 0;
    unlink(tmpl);
    if (!ok) { fprintf(stderr, "config is not valid JSON\n"); return 1; }
    if (g_config_rejects > 0) {
        fprintf(stderr, "refusing to apply: %d value(s) rejected (see above)\n", g_config_rejects);
        return 1;
    }

    if (geteuid() != 0) { fprintf(stderr, "fanctl apply: must be root\n"); return 1; }

    // Atomic replace, so the daemon can never read a half-written config.
    char tmp2[] = "/etc/fanctl.json.XXXXXX";
    int fd = mkstemp(tmp2);
    if (fd < 0) { fprintf(stderr, "mkstemp: %s\n", strerror(errno)); return 1; }
    int wrote = write(fd, buf, used) == (ssize_t)used;
    fchmod(fd, 0644);
    fchown(fd, 0, 0);
    close(fd);
    if (!wrote || rename(tmp2, CONFIG_PATH) != 0) {
        unlink(tmp2);
        fprintf(stderr, "cannot install %s: %s\n", CONFIG_PATH, strerror(errno));
        return 1;
    }

    // Nudge the running daemon. Absent or stale pid is not an error: launchd will
    // pick the new config up on its next start.
    int dir = state_dir_open(0);
    if (dir >= 0) {
        int pfd = openat(dir, PID_NAME, O_RDONLY | O_NOFOLLOW);
        if (pfd >= 0) {
            char pb[32] = {0};
            ssize_t pn = read(pfd, pb, sizeof pb - 1);
            close(pfd);
            long pid = pn > 0 ? strtol(pb, NULL, 10) : 0;
            // Confirm the target is still fanctl. The pidfile survives the
            // 3-strike exit and any SIGKILL, so a recycled PID would otherwise
            // take a root signal meant for us.
            char exe[4 * MAXPATHLEN];
            int isours = pid > 1
                && proc_pidpath((pid_t)pid, exe, sizeof exe) > 0
                && strcmp(exe, "/usr/local/libexec/fanctl") == 0;
            if (isours && kill((pid_t)pid, SIGUSR1) == 0) {
                printf("config applied, daemon reloaded\n");
                return 0;
            }
        }
    }
    printf("config applied (no running daemon to reload)\n");
    return 0;
}

static void usage(void) {
    fprintf(stderr,
        "usage: fanctl [-c config] <command>\n"
        "  status            show fans and hottest sensor (no root)\n"
        "  run               control loop (root; normally run by launchd)\n"
        "  set <rpm>         pin every fan (root)\n"
        "  precool <dur> [pct]  hold a floor for a while, e.g. \"15m\" or \"10m 100\" (root)\n"
        "  standby <dur>        hand the fans to macOS until the deadline; 0 cancels (root)\n"
        "  calibrate [dur]      find this machine's sensor keys by measurement (root)\n"
        "  stock             what macOS itself runs these fans at, as measured (no root)\n"
        "  auto              hand control back to macOS (root)\n"
        "  apply             replace the config from stdin and reload (root)\n");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        // /etc is root-owned 0755. /usr/local/etc is group-writable on Homebrew
        // installs, which would let any admin process steer a root daemon.
        const char *cfg_path = "/etc/fanctl.json";
        int a = 1;
        if (argc > 2 && !strcmp(argv[1], "-c")) { cfg_path = argv[2]; a = 3; }
        if (a >= argc) { usage(); return 2; }

        config_t cfg;
        config_defaults(&cfg);
        config_load(&cfg, cfg_path);

        // `apply` only rewrites a file and signals; requiring SMC access would
        // make a config change fail for an unrelated reason, and the
        // discover_sensors failure path below releases the fans — which would
        // pull them out from under the daemon that is currently running.
        if (!strcmp(argv[a], "apply")) return cmd_apply();

        if (smc_open() != 0) {
            fprintf(stderr, "cannot open SMC (AppleSMCKeysEndpoint)\n");
            return 1;
        }
        if (discover_fans() != 0) { fprintf(stderr, "no controllable fans found\n"); return 1; }

        // BEFORE discover_sensors, which is the whole point: on a Mac whose
        // FourCCs differ from the configured prefixes, discovery finds nothing
        // and every other verb rightly refuses — but calibrate is the tool for
        // exactly that machine, and gating it behind discovery made it
        // unrunnable precisely where it is needed.
        if (!strcmp(argv[a], "calibrate"))
            return cmd_calibrate(&cfg, a + 1 < argc ? argv[a + 1] : NULL);

        // Same reasoning for the verbs that do not need a sensor at all. These
        // are the escape hatches: `auto` hands the fans back, `standby 0`
        // cancels a stand-down, `precool` is a manual override, `status` says
        // what is going on. Gating them behind discovery meant a bad "sensors"
        // edit — the very mistake you would use them to recover from — made
        // every one of them exit 1, leaving `rm /var/run/fanctl/standby` as the
        // only way out.
        if (!strcmp(argv[a], "auto")) return cmd_auto();
        if (!strcmp(argv[a], "standby")) {
            if (a + 1 >= argc) { usage(); return 2; }
            return cmd_standby(argv[a + 1]);
        }
        if (!strcmp(argv[a], "precool")) {
            if (a + 1 >= argc) { usage(); return 2; }
            return cmd_precool(argv[a + 1], a + 2 < argc ? argv[a + 2] : NULL);
        }
        if (!strcmp(argv[a], "set")) {
            if (a + 1 >= argc) { usage(); return 2; }
            return cmd_set(argv[a + 1]);
        }
        // What macOS was observed doing, per fan. Read-only, and deliberately
        // before discover_sensors: this is the answer on a machine whose sensor
        // FourCCs do not match, which is exactly when someone needs it.
        if (!strcmp(argv[a], "stock")) {
            stock_load(0);
            printf("%s — macOS 原厂实测\n", hw_model());
            int any = 0;
            for (int i = 0; i < g_nfan; i++) {
                printf("  fan%d  (%.0f–%.0f rpm)\n", i, (double)g_fan[i].mn, (double)g_fan[i].mx);
                for (int k = 0; k < STOCK_NBUCKET; k++) {
                    if (g_stock[i][k].n <= 0) continue;
                    double rpm = g_stock[i][k].sum / g_stock[i][k].n;
                    double span = g_fan[i].mx - g_fan[i].mn;
                    printf("    %2d–%2dC  %5.0f rpm  (%.0f%%)  n=%d%s\n",
                           STOCK_LO_C + k * STOCK_BUCKET_C,
                           STOCK_LO_C + (k + 1) * STOCK_BUCKET_C - 1, rpm,
                           // Clamped, exactly as stock_lookup does. macOS parks
                           // these fans BELOW their own reported minimum — 0 rpm
                           // against a 1200 rpm floor — and 0 rpm is recorded on
                           // purpose, so the raw ratio prints "(-26%)" for the
                           // most important row in the table. A negative share of
                           // a fan's range is not a reading anyone can act on.
                           span > 0 ? fmin(100.0, fmax(0.0,
                               (rpm - g_fan[i].mn) / span * 100.0)) : 0,
                           g_stock[i][k].n,
                           g_stock[i][k].n >= STOCK_MIN_N ? "" : "  (样本不足,暂不采信)");
                    any = 1;
                }
            }
            if (!any) printf("  还没有实测数据 —— 守护进程在把风扇交给 macOS 时会自动积累\n");
            return 0;
        }
        // `status` reports discovery's result, so it runs discovery — but it
        // must not fail when there is nothing to report.
        if (!strcmp(argv[a], "status")) {
            discover_sensors(&cfg);
            return cmd_status(&cfg);
        }

        // From here on the fans are known, so any failure exit must hand them back
        // — otherwise a bad config edit strands them at their last manual speed.
        if (discover_sensors(&cfg) != 0 && !any_sensorless_fan(&cfg)) {
            fprintf(stderr, "no sensors matched; check \"sensors\" in %s\n", cfg_path);
            release_and_warn();
            return 1;
        }

        if (!strcmp(argv[a], "run")) return cmd_run(&cfg, cfg_path);
        usage();
        return 2;
    }
}
