// SPDX-License-Identifier: MPL-2.0
// Vectors for the app's port of the firmware's play queue (mobile/lib/domain/playback/play_queue.dart, shuffle.dart and
// queue_session.dart), printed by the firmware's own app/runtime/play_queue.c compiled for the host. The file is
// #included (read only, never changed) so that the static helpers the port must match bit for bit (the xorshift32
// generator, rnd_below, the keyed Feistel permutation) can be printed too.
//
//   - "xorshift": pq_seed(seed), then the generator's state and outputs, and rnd_below(n) answers.
//   - "feistel": perm(x, n, key) forward and inverse: whole permutations for small n, samples for large n.
//   - "scenarios": scripted and generated op sequences, replayed in order on one play_queue_t. After every op: its result
//     and the whole queue ("q": pos, count, shuffle, repeat, lib, wrap_first (-1 for none), rng, lib_key, lib_rot, and the
//     entry at each slot, the first 64 for a library range; null when the slots are the same as after the step before).
//
// Ops beginning "p_" are the queue decisions of app/runtime/player.c, which needs the OS, the audio core and the card and
// so cannot be compiled here: each is a line-for-line copy of the player.c code it names, over the same play_queue.c calls.
// After a "p_" op the vector also holds "p": [g_auto, g_skips].
//
// Built and run by scripts/app/gen-queue-vectors.sh; mobile/test/domain/playback/play_queue_vectors_test.dart replays the output,
// committed as mobile/test/fixtures/queue/firmware_vectors.json.
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "play_queue.c"

/* ---- JSON ---- */
static bool g_first;
static void sep(void) {
    if (!g_first) {
        printf(",");
    }
    g_first = false;
}

/* ---- the queue under test, and player.c's state around it ---- */
static play_queue_t g_q;
static pq_snapshot_t g_snap;
static bool g_auto;      /* player.c:33 */
static uint32_t g_skips; /* player.c:43 (uint16_t there, which wraps past 65,535 skips: a firmware bug; the queues here are far shorter) */
static int g_status;     /* 0 idle, 1 opening, 2 playing, 3 error: g_info.state, as far as the queue decisions read it */
static uint8_t g_set_shuffle, g_set_repeat; /* SETTING_SHUFFLE, SETTING_REPEAT */

static const char *move_name(pq_move_t m) {
    switch (m) {
    case PQ_MOVED: return "moved";
    case PQ_RESTART: return "restart";
    case PQ_END: return "end";
    case PQ_WRAPPED: return "wrapped";
    }
    return "?";
}

// The slots are printed only when they differ from the previous step's (null: unchanged), to keep the file small.
static uint32_t g_last_slots[PLAY_QUEUE_MAX_TRACKS];
static uint32_t g_last_n = 0xFFFFFFFFu;
static void dump_q(void) {
    printf("\"q\":[%u,%u,%u,%u,%u,%lld,%u,%u,%u,", (unsigned)g_q.pos, (unsigned)g_q.count, (unsigned)g_q.shuffle, (unsigned)g_q.repeat,
           (unsigned)g_q.lib, g_q.wrap_first == PLAY_QUEUE_NO_ENTRY ? -1LL : (long long)g_q.wrap_first, (unsigned)g_q.rng,
           (unsigned)g_q.lib_key, (unsigned)g_q.lib_rot);
    uint32_t n = g_q.count;
    if (g_q.lib && n > 64) {
        n = 64;
    }
    uint32_t slots[PLAY_QUEUE_MAX_TRACKS];
    bool same = n == g_last_n;
    for (uint32_t i = 0; i < n; i++) {
        slots[i] = pq_entry(&g_q, i);
        same = same && slots[i] == g_last_slots[i];
    }
    if (same) {
        printf("null]");
        return;
    }
    printf("[");
    for (uint32_t i = 0; i < n; i++) {
        printf(i ? ",%u" : "%u", (unsigned)slots[i]);
        g_last_slots[i] = slots[i];
    }
    g_last_n = n;
    printf("]]");
}

/* ---- player.c, the queue decisions (see the line numbers) ---- */

// player.c:137 reseed(): the tick count at the user's action (here an injected value), mixed with the generator's state.
static void p_reseed(uint32_t entropy) { pq_seed(&g_q, entropy * 2654435761u ^ g_q.rng); }

// player.c:255 go_idle()
static void go_idle(void) {
    g_status = 0;
    pq_clear(&g_q);
    g_auto = false;
}

// player.c:273 begin_track()
static void begin_track(bool automatic) {
    g_status = 1;
    g_auto = automatic;
    if (!automatic) {
        g_skips = 0;
    }
}

// player.c:368 track_over()
static const char *track_over(void) {
    pq_move_t mv = g_q.count != 0 ? pq_auto_next(&g_q) : PQ_END;
    if (mv != PQ_END) {
        begin_track(true);
        return mv == PQ_RESTART ? "repeat" : mv == PQ_WRAPPED ? "wrap" : "auto";
    }
    go_idle();
    return "end";
}

// player.c:412-424, the skip branch of service(): a track the queue moved on to cannot be played (the state is the error the start
// left). service() runs on every poll (player_service, player.c:471) and first thing in player_next, player_prev and player_seek, so the
// test is made again while the error stays: a mode change can make a skip possible later. NULL when it does not skip.
static const char *service_failed(void) {
    if (g_status == 3 && g_auto && g_q.count != 0 && (g_q.repeat == PQ_REPEAT_ALL ? g_skips < g_q.count : pq_has_next(&g_q))) {
        g_skips++;
        (void)pq_next(&g_q);
        begin_track(true);
        return "skip";
    }
    return NULL;
}

// The start failed: the state is the error, and service() looks at it.
static const char *failed(void) {
    g_status = 3;
    const char *r = service_failed();
    return r != NULL ? r : "error";
}

// player.c:945 player_file_started()
static void started(void) {
    g_status = 2;
    g_skips = 0;
}

/* ---- ops ---- */
enum {
    END_ = 0,
    SEED,     /* pq_seed(a) */
    PREP,     /* q->shuffle = a; q->repeat = b (as player.c sets the saved modes before a build) */
    BUILD,    /* pq_build of a folder of a playable files, entry b current */
    RANGE,    /* pq_build_range, count a, start b (-1: PLAY_QUEUE_NO_ENTRY, a random one) */
    SHUF,     /* pq_set_shuffle(a) */
    REP,      /* pq_set_repeat(a) */
    NEXT,     /* pq_next */
    AUTO,     /* pq_auto_next */
    PREV,     /* pq_prev(a) */
    HASNEXT,  /* pq_has_next */
    PEEK,     /* pq_peek_auto: the entry, or -1 */
    COMMIT,   /* pq_commit(a) */
    SNAP,     /* pq_snapshot */
    RESTORE,  /* pq_restore */
    CLEAR,    /* pq_clear */
    P_SETTINGS, /* the saved modes: SETTING_SHUFFLE = a, SETTING_REPEAT = b */
    P_LIST,   /* player.c:592 player_play_folder: count a, index b, tick c */
    P_RANGE,  /* player.c:577 player_play_library: count a, start b (-1 random), shuffle_all c, tick d */
    P_SHUF,   /* player.c:139 player_set_shuffle(a), tick b */
    P_REP,    /* player.c:147 player_set_repeat(a) */
    P_NEXT,   /* player.c:646 player_next */
    P_PREV,   /* player.c:667 player_prev: a frames played at rate b */
    P_OVER,   /* player.c:404 service(): the track played to its end: track_over */
    P_SEEK,   /* player.c:684 player_seek to frame a of b, seekable c (b = 0: the length is unknown) */
    P_SETTLE, /* the track being opened starts, or fails when its entry is in mask a; repeated while a skip opens another */
    P_GAPLESS, /* player.c:346 apply_next: the audio core went on to entry a by itself */
};

static const char *const k_names[] = {"",       "seed",   "prep",    "build",    "range",   "shuffle", "repeat",
                                      "next",   "auto",   "prev",    "has_next", "peek",    "commit",  "snapshot",
                                      "restore", "clear", "p_settings", "p_list", "p_range", "p_shuffle", "p_repeat",
                                      "p_next", "p_prev", "p_over",  "p_seek",   "p_settle", "p_gapless"};
static const int k_args[] = {0, 1, 2, 2, 2, 1, 1, 0, 0, 1, 0, 0, 1, 0, 0, 0, 2, 3, 4, 2, 1, 0, 2, 0, 3, 1, 1};

typedef struct {
    int op;
    long long a, b, c, d;
} op_t;

static file_entry_t g_files[PLAY_QUEUE_MAX_TRACKS];

static void run_op(const op_t *o) {
    sep();
    printf("{\"op\":[\"%s\"", k_names[o->op]);
    const long long args[4] = {o->a, o->b, o->c, o->d};
    for (int i = 0; i < k_args[o->op]; i++) {
        printf(",%lld", args[i]);
    }
    printf("],\"r\":");
    bool player = o->op >= P_SETTINGS;
    switch (o->op) {
    case SEED: pq_seed(&g_q, (uint32_t)o->a); printf("null"); break;
    case PREP:
        g_q.shuffle = (uint8_t)o->a;
        g_q.repeat = (uint8_t)o->b;
        printf("null");
        break;
    case BUILD: {
        for (uint32_t i = 0; i < (uint32_t)o->a; i++) {
            memset(&g_files[i], 0, sizeof g_files[i]);
            snprintf(g_files[i].name, sizeof g_files[i].name, "%03u.flac", (unsigned)i);
        }
        printf(pq_build(&g_q, "/m", g_files, (uint32_t)o->a, (uint32_t)o->b) ? "true" : "false");
        break;
    }
    case RANGE: {
        pq_range_t r = {.order = 0, .first = 0, .count = (uint32_t)o->a};
        printf(pq_build_range(&g_q, &r, o->b < 0 ? PLAY_QUEUE_NO_ENTRY : (uint32_t)o->b) ? "true" : "false");
        break;
    }
    case SHUF: pq_set_shuffle(&g_q, (pq_shuffle_t)o->a); printf("null"); break;
    case REP: pq_set_repeat(&g_q, (pq_repeat_t)o->a); printf("null"); break;
    case NEXT: printf("\"%s\"", move_name(pq_next(&g_q))); break;
    case AUTO: printf("\"%s\"", move_name(pq_auto_next(&g_q))); break;
    case PREV: printf("\"%s\"", move_name(pq_prev(&g_q, (uint32_t)o->a))); break;
    case HASNEXT: printf(pq_has_next(&g_q) ? "true" : "false"); break;
    case PEEK: {
        uint32_t e = 0;
        if (pq_peek_auto(&g_q, &e)) {
            printf("%u", (unsigned)e);
        } else {
            printf("-1");
        }
        break;
    }
    case COMMIT: printf("\"%s\"", move_name(pq_commit(&g_q, (uint32_t)o->a))); break;
    case SNAP: pq_snapshot(&g_q, &g_snap); printf("null"); break;
    case RESTORE: pq_restore(&g_q, &g_snap); printf("null"); break;
    case CLEAR: pq_clear(&g_q); printf("null"); break;
    case P_SETTINGS:
        g_set_shuffle = (uint8_t)o->a;
        g_set_repeat = (uint8_t)o->b;
        printf("null");
        break;
    case P_LIST: { // player_play_folder
        p_reseed((uint32_t)o->c);
        pq_set_repeat(&g_q, (pq_repeat_t)g_set_repeat);
        g_q.shuffle = g_set_shuffle;
        for (uint32_t i = 0; i < (uint32_t)o->a; i++) {
            memset(&g_files[i], 0, sizeof g_files[i]);
            snprintf(g_files[i].name, sizeof g_files[i].name, "%03u.flac", (unsigned)i);
        }
        if (!pq_build(&g_q, "/m", g_files, (uint32_t)o->a, (uint32_t)o->b)) {
            printf("null");
            break;
        }
        begin_track(false);
        printf("\"start\"");
        break;
    }
    case P_RANGE: { // player_play_library
        p_reseed((uint32_t)o->d);
        pq_set_repeat(&g_q, (pq_repeat_t)g_set_repeat);
        g_q.shuffle = o->c ? 1u : g_set_shuffle;
        pq_range_t r = {.order = 0, .first = 0, .count = (uint32_t)o->a};
        if (!pq_build_range(&g_q, &r, o->b < 0 ? PLAY_QUEUE_NO_ENTRY : (uint32_t)o->b)) {
            printf("null");
            break;
        }
        begin_track(false);
        printf(o->c ? "\"shuffle all\"" : "\"start\"");
        break;
    }
    case P_SHUF: // player_set_shuffle
        g_set_shuffle = (uint8_t)o->a;
        p_reseed((uint32_t)o->b);
        pq_set_shuffle(&g_q, (pq_shuffle_t)o->a);
        { /* the next service() poll: a failed track may now be skippable */
            const char *r = service_failed();
            printf("%s", r != NULL ? "\"skip\"" : "null");
        }
        break;
    case P_REP: // player_set_repeat
        g_set_repeat = (uint8_t)o->a;
        pq_set_repeat(&g_q, (pq_repeat_t)o->a);
        { /* the next service() poll, as for P_SHUF */
            const char *r = service_failed();
            printf("%s", r != NULL ? "\"skip\"" : "null");
        }
        break;
    case P_NEXT: // player_next
        if (g_status != 0 && g_q.count != 0) {
            pq_move_t mv = pq_next(&g_q);
            if (mv != PQ_END) {
                begin_track(false);
                printf(mv == PQ_WRAPPED ? "\"wrap\"" : "\"next\"");
            } else {
                go_idle();
                printf("\"end\"");
            }
        } else {
            printf("null");
        }
        break;
    case P_PREV: // player_prev: elapsed in whole seconds, (g_base_frames + st.pcm_frames) / g_info.rate
        if (g_status != 0 && g_q.count != 0) {
            uint32_t elapsed = (uint32_t)o->a / (uint32_t)o->b;
            pq_move_t mv = pq_prev(&g_q, elapsed);
            begin_track(false);
            printf(mv == PQ_MOVED ? "\"prev\"" : "\"restart\"");
        } else {
            printf("null");
        }
        break;
    case P_OVER: // service(): the track played to its end (playing or paused)
        if (g_status == 2) {
            printf("\"%s\"", track_over());
        } else {
            printf("null");
        }
        break;
    case P_SEEK: { // player_seek
        /* service() first: a skip it starts (a.start) refuses the seek */
        const char *r = service_failed();
        /* ok: not a start or stop from service(), seekable, a known rate and length, playing or paused (the second seek of a seek
         * still opening is not modelled; g_path is set while a track is current). The rate is implied: frames are given. */
        bool ok = r == NULL && o->c != 0 && o->b != 0 && g_status == 2;
        if (r != NULL) {
            printf("\"%s\"", r);
        } else if (ok && (uint64_t)o->a >= (uint64_t)o->b) {
            printf("\"%s\"", track_over()); /* the end of the track, as if it had played out */
        } else if (ok) {
            printf("\"seek\""); /* a restart of the same track at the frame: the queue does not move */
        } else {
            printf("\"refused\"");
        }
        break;
    }
    case P_SETTLE: { // the start answers: player_file_started(), or a failure and service()'s skip
        printf("[");
        bool first = true;
        while (g_status == 1) {
            uint32_t e = pq_entry(&g_q, g_q.pos);
            const char *r;
            if (e < 63 && ((uint64_t)o->a >> e & 1u)) {
                r = failed();
            } else {
                started();
                r = "started";
            }
            printf(first ? "\"%s\"" : ",\"%s\"", r);
            first = false;
        }
        printf("]");
        break;
    }
    case P_GAPLESS: // apply_next(): only while playing; g_auto and g_skips are left as they are
        if (g_status == 2) {
            pq_move_t mv = pq_commit(&g_q, (uint32_t)o->a);
            if (mv == PQ_END) {
                printf("\"end\"");
            } else {
                printf(mv == PQ_RESTART ? "\"gapless repeat\"" : mv == PQ_WRAPPED ? "\"gapless wrap\"" : "\"gapless\"");
            }
        } else {
            printf("null");
        }
        break;
    default: break;
    }
    printf(",");
    dump_q();
    if (player) {
        printf(",\"p\":[%d,%u]", g_auto ? 1 : 0, (unsigned)g_skips);
    }
    printf("}\n");
}

static void reset_all(void) {
    memset(&g_q, 0, sizeof g_q);
    pq_clear(&g_q);
    memset(&g_snap, 0, sizeof g_snap);
    g_auto = false;
    g_skips = 0;
    g_status = 0;
    g_set_shuffle = 0;
    g_set_repeat = 0;
    g_last_n = 0xFFFFFFFFu;
}

static bool g_first_scenario = true;
static void scenario(const char *name, const op_t *ops) {
    if (!g_first_scenario) {
        printf(",\n");
    }
    g_first_scenario = false;
    reset_all();
    printf("{\"name\":\"%s\",\"steps\":[\n", name);
    g_first = true;
    for (const op_t *o = ops; o->op != END_; o++) {
        run_op(o);
    }
    printf("]}");
}

#define S(name, ...)                                                                                                                       \
    do {                                                                                                                                   \
        static const op_t ops_[] = {__VA_ARGS__, {END_, 0, 0, 0, 0}};                                                                     \
        scenario(name, ops_);                                                                                                              \
    } while (0)

/* ---- a small deterministic generator for the generated scenarios (the vectors must not change between runs) ---- */
static uint32_t g_gen = 0x2545F491u;
static uint32_t grnd(uint32_t n) {
    g_gen = g_gen * 1664525u + 1013904223u;
    return (g_gen >> 8) % n;
}

static void generated(int index, bool player) {
    if (!g_first_scenario) {
        printf(",\n");
    }
    g_first_scenario = false;
    reset_all();
    printf("{\"name\":\"generated %s %d\",\"steps\":[\n", player ? "player" : "queue", index);
    g_first = true;
    op_t o;
    memset(&o, 0, sizeof o);
    o.op = SEED;
    o.a = grnd(0x7FFFFFFFu);
    o.a = o.a * 2 + grnd(2); /* two calls, in order */
    run_op(&o);
    for (int step = 0; step < 70; step++) {
        memset(&o, 0, sizeof o);
        uint32_t count = g_q.count != 0 ? g_q.count : 1;
        if (!player) {
            switch (grnd(16)) {
            case 0:
                if (grnd(2)) {
                    o.op = BUILD;
                    o.a = 1 + grnd(grnd(4) == 0 ? 3 : 40);
                    o.b = grnd((uint32_t)o.a + 1); /* sometimes one past the end: refused */
                } else {
                    o.op = RANGE;
                    o.a = grnd(8) == 0 ? 1 + grnd(2000000000u) : 1 + grnd(60);
                    o.b = grnd(3) == 0 ? -1LL : (long long)grnd((uint32_t)o.a);
                }
                break;
            case 1: o.op = PREP; o.a = grnd(2); o.b = grnd(3); break;
            case 2: o.op = SHUF; o.a = grnd(2); break;
            case 3: o.op = REP; o.a = grnd(3); break;
            case 4: case 5: o.op = NEXT; break;
            case 6: case 7: o.op = AUTO; break;
            case 8: o.op = PREV; o.a = grnd(7); break;
            case 9: o.op = HASNEXT; break;
            case 10: case 11: o.op = PEEK; break;
            case 12: o.op = COMMIT; o.a = grnd(count + 1); break;
            case 13:
            case 14: { /* the player's rollback: a snapshot, a move, the snapshot put back (only ever on the same queue) */
                o.op = SNAP;
                run_op(&o);
                static const int moves[] = {NEXT, AUTO, PREV, COMMIT};
                o.op = moves[grnd(4)];
                o.a = o.op == PREV ? grnd(7) : o.op == COMMIT ? grnd(count + 1) : 0;
                run_op(&o);
                o.op = RESTORE;
                o.a = 0;
                break;
            }
            default: o.op = SEED; o.a = grnd(0xFFFFFFFFu); break;
            }
        } else {
            switch (grnd(16)) {
            case 0:
                if (grnd(2)) {
                    o.op = P_LIST;
                    o.a = 1 + grnd(grnd(4) == 0 ? 3 : 30);
                    o.b = grnd((uint32_t)o.a);
                    o.c = grnd(0xFFFFFFFFu);
                } else {
                    o.op = P_RANGE;
                    o.a = 1 + grnd(50);
                    o.b = grnd(3) == 0 ? -1LL : (long long)grnd((uint32_t)o.a);
                    o.c = grnd(3) == 0;
                    o.d = grnd(0xFFFFFFFFu);
                }
                break;
            case 1: o.op = P_SETTINGS; o.a = grnd(2); o.b = grnd(3); break;
            case 2: o.op = P_SHUF; o.a = grnd(2); o.b = grnd(0xFFFFFFFFu); break;
            case 3: o.op = P_REP; o.a = grnd(3); break;
            case 4: case 5: o.op = P_NEXT; break;
            case 6: o.op = P_PREV; o.a = grnd(6 * 44100); o.b = 44100; break;
            case 7: case 8: o.op = P_OVER; break;
            case 9: o.op = P_SEEK; o.b = grnd(8) == 0 ? 0 : 44100 * 200; o.a = grnd(4) == 0 ? o.b + grnd(3) : grnd(44100 * 200); o.c = grnd(8) != 0; break;
            case 10: case 11: case 12: o.op = P_SETTLE; o.a = grnd(3) == 0 ? (long long)(grnd(0xFFFFFFFFu) & grnd(0xFFFFFFFFu)) : 0; break;
            case 13: o.op = PEEK; break;
            case 14: o.op = P_GAPLESS; o.a = grnd(count); break;
            default: o.op = P_SETTLE; o.a = 0; break;
            }
        }
        run_op(&o);
    }
    printf("]}");
}

/* ---- the generator and the permutation on their own ---- */
static void xorshift_vectors(void) {
    static const uint32_t seeds[] = {0u, 1u, 2u, 3u, 42u, 1000u, 0x9E3779B9u, 0x80000000u, 0xFFFFFFFFu, 0x2545F491u, 123456789u};
    static const uint32_t ns[] = {1u, 2u, 3u, 7u, 40u, 128u, 1000u, 65536u, 2000000000u, 0x7FFFFFFFu};
    for (size_t s = 0; s < sizeof seeds / sizeof seeds[0]; s++) {
        printf(s ? ",\n" : "\n");
        play_queue_t q;
        memset(&q, 0, sizeof q);
        pq_seed(&q, seeds[s]);
        printf("{\"seed\":%u,\"state\":%u,\"next\":[", (unsigned)seeds[s], (unsigned)q.rng);
        for (int i = 0; i < 8; i++) {
            printf(i ? ",%u" : "%u", (unsigned)rnd(&q));
        }
        printf("],\"below\":[");
        for (size_t i = 0; i < sizeof ns / sizeof ns[0]; i++) {
            printf(i ? ",[%u,%u]" : "[%u,%u]", (unsigned)ns[i], (unsigned)rnd_below(&q, ns[i]));
        }
        printf("]}");
    }
    /* an unseeded state of 0 (a zeroed struct): rnd() starts from the constant */
    play_queue_t z;
    memset(&z, 0, sizeof z);
    printf(",\n{\"seed\":null,\"state\":0,\"next\":[");
    for (int i = 0; i < 8; i++) {
        printf(i ? ",%u" : "%u", (unsigned)rnd(&z));
    }
    printf("],\"below\":[]}");
}

static void feistel_vectors(void) {
    static const uint32_t keys[] = {0u, 1u, 0xDEADBEEFu, 0x9E3779B9u, 0xFFFFFFFFu};
    static const uint32_t small[] = {1u, 2u, 3u, 4u, 5u, 7u, 8u, 9u, 16u, 17u, 31u, 64u, 100u, 255u, 256u, 1000u};
    static const uint32_t large[] = {4097u, 65535u, 65536u, 65537u, 1000003u, 20000000u, 1073741824u, 2000000000u, 0x7FFFFFFFu};
    bool first = true;
    for (size_t k = 0; k < sizeof keys / sizeof keys[0]; k++) {
        for (size_t s = 0; s < sizeof small / sizeof small[0]; s++) {
            printf(first ? "\n" : ",\n");
            first = false;
            uint32_t n = small[s];
            printf("{\"n\":%u,\"key\":%u,\"half\":%u,\"x\":\"all\",\"fwd\":[", (unsigned)n, (unsigned)keys[k], (unsigned)half_bits(n));
            for (uint32_t x = 0; x < n; x++) {
                printf(x ? ",%u" : "%u", (unsigned)perm(x, n, keys[k], false));
            }
            printf("],\"inv\":[");
            for (uint32_t x = 0; x < n; x++) {
                printf(x ? ",%u" : "%u", (unsigned)perm(x, n, keys[k], true));
            }
            printf("]}");
        }
        for (size_t s = 0; s < sizeof large / sizeof large[0]; s++) {
            uint32_t n = large[s];
            printf(",\n{\"n\":%u,\"key\":%u,\"half\":%u,\"x\":[", (unsigned)n, (unsigned)keys[k], (unsigned)half_bits(n));
            uint32_t xs[16];
            for (int i = 0; i < 16; i++) {
                xs[i] = i < 4 ? (uint32_t)i : i < 8 ? n - 1u - (uint32_t)(i - 4) : grnd(n);
                printf(i ? ",%u" : "%u", (unsigned)xs[i]);
            }
            printf("],\"fwd\":[");
            for (int i = 0; i < 16; i++) {
                printf(i ? ",%u" : "%u", (unsigned)perm(xs[i], n, keys[k], false));
            }
            printf("],\"inv\":[");
            for (int i = 0; i < 16; i++) {
                printf(i ? ",%u" : "%u", (unsigned)perm(xs[i], n, keys[k], true));
            }
            printf("]}");
        }
    }
}

int main(void) {
    printf("{\"source\":\"app/runtime/play_queue.c and the queue decisions of app/runtime/player.c\",\n");
    printf("\"q\":[\"pos\",\"count\",\"shuffle\",\"repeat\",\"lib\",\"wrap_first\",\"rng\",\"lib_key\",\"lib_rot\",\"slots\"],\n");
    printf("\"xorshift\":[");
    xorshift_vectors();
    printf("],\n\"feistel\":[");
    feistel_vectors();
    printf("],\n\"scenarios\":[\n");

    /* ---- list (folder) queues ---- */
    S("list: in order from the chosen track, Next to the end", {SEED, 7}, {BUILD, 5, 2}, {HASNEXT}, {NEXT}, {NEXT}, {HASNEXT}, {NEXT},
      {AUTO}, {PEEK});
    S("list: a start that is not in the folder builds nothing", {SEED, 7}, {BUILD, 5, 2}, {BUILD, 5, 5}, {NEXT}, {PREV, 0});
    S("list: one song", {SEED, 9}, {BUILD, 1, 0}, {HASNEXT}, {NEXT}, {AUTO}, {PEEK}, {PREV, 0}, {REP, 1}, {AUTO}, {PEEK}, {NEXT},
      {REP, 2}, {PEEK}, {NEXT}, {AUTO}, {SHUF, 1}, {PEEK}, {AUTO}, {NEXT}, {PREV, 0});
    S("list: Previous restarts after more than 3 whole seconds, and on the first song", {SEED, 3}, {BUILD, 6, 3}, {PREV, 0}, {PREV, 2},
      {PREV, 3}, {PREV, 4}, {PREV, 100}, {NEXT}, {PREV, 3}, {PREV, 3}, {PREV, 3}, {PREV, 3}, {PREV, 0}, {REP, 2}, {PREV, 0});
    S("list: repeat one loops automatic advances only", {SEED, 5}, {BUILD, 4, 1}, {REP, 1}, {PEEK}, {AUTO}, {AUTO}, {NEXT}, {PEEK},
      {NEXT}, {NEXT}, {AUTO}, {NEXT}, {PREV, 1});
    S("list: repeat all wraps to the first song in list order", {SEED, 5}, {BUILD, 4, 2}, {REP, 2}, {NEXT}, {PEEK}, {AUTO}, {PEEK},
      {NEXT}, {NEXT}, {NEXT}, {NEXT}, {AUTO}, {PREV, 0});
    S("list: shuffle on puts the current song at slot 0 and permutes the rest", {SEED, 99}, {BUILD, 40, 17}, {SHUF, 1}, {NEXT}, {NEXT},
      {PREV, 1}, {SHUF, 0}, {SHUF, 0}, {SHUF, 1}, {SHUF, 1});
    S("list: shuffle set before the build", {SEED, 12345}, {SHUF, 1}, {BUILD, 40, 0}, {BUILD, 40, 39}, {SEED, 7}, {BUILD, 12, 4},
      {SEED, 8}, {BUILD, 12, 4});
    S("list: shuffle toggled mid-queue, then Next and Previous", {SEED, 21}, {BUILD, 10, 0}, {NEXT}, {NEXT}, {SHUF, 1}, {NEXT}, {NEXT},
      {PREV, 0}, {SHUF, 0}, {NEXT}, {PREV, 0}, {SHUF, 1}, {PEEK}, {SHUF, 0}, {SHUF, 1}, {NEXT});
    S("list: a shuffled round plays every song once, then ends without repeat", {SEED, 5}, {PREP, 1, 0}, {BUILD, 12, 3}, {AUTO}, {AUTO},
      {AUTO}, {AUTO}, {AUTO}, {AUTO}, {AUTO}, {AUTO}, {AUTO}, {AUTO}, {AUTO}, {AUTO}, {AUTO}, {PEEK});
    S("list: repeat all under shuffle reshuffles and never opens with the song that just ended", {SEED, 77}, {PREP, 1, 2}, {BUILD, 5, 0},
      {NEXT}, {NEXT}, {NEXT}, {NEXT}, {PEEK}, {PEEK}, {AUTO}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT},
      {NEXT}, {NEXT}, {NEXT}, {NEXT});
    S("list: wrap under shuffle with two songs", {SEED, 2}, {PREP, 1, 2}, {BUILD, 2, 1}, {NEXT}, {NEXT}, {NEXT}, {PEEK}, {AUTO}, {PEEK},
      {AUTO}, {AUTO}, {AUTO});
    S("list: the look-ahead fixes the next round's opener until a mode change", {SEED, 31}, {PREP, 1, 2}, {BUILD, 6, 2}, {NEXT}, {NEXT},
      {NEXT}, {NEXT}, {NEXT}, {PEEK}, {PEEK}, {REP, 2}, {PEEK}, {SHUF, 1}, {PEEK}, {PREV, 0}, {NEXT}, {PEEK}, {COMMIT, 0});
    S("list: commit follows the plan, or pulls in the entry that played", {SEED, 13}, {PREP, 1, 0}, {BUILD, 8, 0}, {PEEK}, {COMMIT, 99},
      {PEEK}, {SNAP}, {COMMIT, 5}, {COMMIT, 5}, {RESTORE}, {SHUF, 0}, {COMMIT, 1}, {COMMIT, 6}, {COMMIT, 7}, {COMMIT, 3}, {REP, 2},
      {SHUF, 1}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {COMMIT, 2}, {SHUF, 0}, {NEXT}, {NEXT}, {NEXT}, {NEXT},
      {NEXT}, {NEXT}, {NEXT}, {COMMIT, 4});
    S("list: a snapshot puts a reshuffled wrap back", {SEED, 44}, {PREP, 1, 2}, {BUILD, 7, 6}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT},
      {NEXT}, {SNAP}, {NEXT}, {RESTORE}, {NEXT}, {SNAP}, {AUTO}, {RESTORE}, {CLEAR}, {NEXT}, {PREV, 0}, {PEEK}, {COMMIT, 0});

    /* ---- library range queues ---- */
    S("range: in order from the chosen song", {SEED, 7}, {RANGE, 6, 4}, {NEXT}, {NEXT}, {AUTO}, {PREV, 0}, {PREV, 0}, {PREV, 9});
    S("range: empty, too big and out-of-range starts build nothing", {SEED, 7}, {RANGE, 0, 0}, {RANGE, 5, 5}, {RANGE, 2147483648LL, 3}, {RANGE, 2147483647, 3},
      {RANGE, 5, -1});
    S("range: one song", {SEED, 7}, {RANGE, 1, -1}, {NEXT}, {REP, 2}, {NEXT}, {SHUF, 1}, {PEEK}, {AUTO}, {REP, 1}, {AUTO}, {PEEK});
    S("range: a random start (Shuffle Songs) and a keyed permutation", {SEED, 1234}, {RANGE, 50, -1}, {PREP, 1, 0}, {RANGE, 50, -1},
      {RANGE, 50, 10}, {SEED, 1234}, {RANGE, 50, 10});
    S("range: shuffle toggled keeps the current song, and back again", {SEED, 61}, {RANGE, 30, 11}, {SHUF, 1}, {NEXT}, {NEXT}, {SHUF, 0},
      {NEXT}, {SHUF, 1}, {PREV, 0}, {PREV, 0}, {SHUF, 0});
    S("range: repeat all wraps, a shuffled round never opens with the last song", {SEED, 3}, {PREP, 1, 2}, {RANGE, 4, 2}, {NEXT}, {NEXT},
      {NEXT}, {PEEK}, {PEEK}, {AUTO}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {NEXT}, {SHUF, 0}, {NEXT}, {NEXT},
      {NEXT}, {NEXT});
    S("range: repeat one and the look-ahead", {SEED, 3}, {RANGE, 5, 4}, {REP, 1}, {PEEK}, {AUTO}, {NEXT}, {REP, 0}, {PEEK}, {AUTO},
      {REP, 2}, {PEEK}, {AUTO});
    S("range: commit follows the plan or rebases on the song that played", {SEED, 17}, {PREP, 1, 0}, {RANGE, 20, 5}, {PEEK}, {COMMIT, 99},
      {SNAP}, {COMMIT, 3}, {COMMIT, 3}, {RESTORE}, {SHUF, 0}, {COMMIT, 6}, {COMMIT, 2}, {COMMIT, 19}, {COMMIT, 0}, {REP, 2},
      {SHUF, 1}, {COMMIT, 9});
    S("range: a library of over a billion songs", {SEED, 555}, {PREP, 1, 2}, {RANGE, 1500000000, 1234567890}, {NEXT}, {PEEK},
      {SHUF, 0}, {NEXT}, {SHUF, 1}, {PREV, 0});
    S("list after range: a folder queue again", {SEED, 9}, {PREP, 1, 0}, {RANGE, 25, 3}, {NEXT}, {BUILD, 6, 2}, {NEXT}, {SHUF, 0},
      {RANGE, 7, 6}, {NEXT});

    /* ---- player.c: the saved modes, Shuffle Songs, the ends, Previous, seek, unplayable songs ---- */
    S("player: the saved modes apply to every new queue", {P_SETTINGS, 1, 2}, {P_LIST, 8, 3, 1000}, {P_SETTLE, 0}, {P_SETTINGS, 0, 1},
      {P_LIST, 8, 3, 2000}, {P_SETTLE, 0}, {P_RANGE, 9, 2, 0, 3000}, {P_SETTLE, 0}, {P_SHUF, 1, 4000}, {P_REP, 2}, {P_RANGE, 9, 2, 0, 5000},
      {P_SETTLE, 0}, {P_LIST, 9, 9, 6000});
    S("player: Shuffle Songs shuffles from a random start without changing the setting", {P_SETTINGS, 0, 0},
      {P_RANGE, 40, -1, 1, 777}, {P_SETTLE, 0}, {P_NEXT}, {P_SETTLE, 0}, {P_RANGE, 40, 5, 0, 778}, {P_SETTLE, 0}, {P_RANGE, 40, -1, 1, 779},
      {P_SETTLE, 0}, {P_RANGE, 40, -1, 0, 780}, {P_SETTLE, 0}, {P_SETTINGS, 1, 0}, {P_RANGE, 40, -1, 1, 781}, {P_SETTLE, 0});
    S("player: Next at the end stops and empties the queue", {P_LIST, 3, 1, 50}, {P_SETTLE, 0}, {P_NEXT}, {P_SETTLE, 0}, {P_NEXT},
      {P_SETTLE, 0}, {P_NEXT}, {P_PREV, 0, 44100});
    S("player: the end of the last song stops; repeat one and repeat all go on", {P_LIST, 3, 1, 50}, {P_SETTLE, 0}, {P_OVER}, {P_SETTLE, 0},
      {P_OVER}, {P_LIST, 3, 2, 51}, {P_SETTLE, 0}, {P_REP, 1}, {P_OVER}, {P_SETTLE, 0}, {P_NEXT}, {P_SETTLE, 0}, {P_REP, 2}, {P_OVER},
      {P_SETTLE, 0}, {P_OVER}, {P_SETTLE, 0}, {P_OVER}, {P_SETTLE, 0}, {P_OVER});
    S("player: Previous at 2.9, 3.0, 3.9 and 4.0 seconds", {P_LIST, 6, 4, 50}, {P_SETTLE, 0}, {P_PREV, 127890, 44100}, {P_SETTLE, 0},
      {P_PREV, 132300, 44100}, {P_SETTLE, 0}, {P_PREV, 171990, 44100}, {P_SETTLE, 0}, {P_PREV, 176400, 44100}, {P_SETTLE, 0},
      {P_PREV, 176399, 44100}, {P_SETTLE, 0}, {P_PREV, 191999, 48000}, {P_SETTLE, 0}, {P_PREV, 192000, 48000}, {P_SETTLE, 0},
      {P_PREV, 0, 44100}, {P_SETTLE, 0}, {P_PREV, 0, 44100});
    S("player: Previous on the first song restarts, even under repeat all", {P_SETTINGS, 0, 2}, {P_LIST, 4, 0, 50}, {P_SETTLE, 0},
      {P_PREV, 0, 44100}, {P_SETTLE, 0}, {P_PREV, 44100 * 10, 44100}, {P_SETTLE, 0}, {P_SHUF, 1, 51}, {P_PREV, 0, 44100}, {P_SETTLE, 0});
    S("player: a seek to or past the end is the end of the track", {P_LIST, 3, 0, 50}, {P_SETTLE, 0}, {P_SEEK, 100, 1000, 1}, {P_SEEK, 999, 1000, 1},
      {P_SEEK, 1000, 1000, 1}, {P_SETTLE, 0}, {P_REP, 1}, {P_SEEK, 5000, 1000, 1}, {P_SETTLE, 0}, {P_REP, 0}, {P_NEXT}, {P_SETTLE, 0},
      {P_SEEK, 1001, 1000, 1});
    S("player: a seek with an unknown length, or in a track that cannot seek, is refused", {P_LIST, 3, 0, 50}, {P_SETTLE, 0},
      {P_SEEK, 0, 0, 1}, {P_SEEK, 10, 0, 1}, {P_SEEK, 10, 1000, 0}, {P_SEEK, 1000, 1000, 0}, {P_SEEK, 10, 1000, 1}, {P_SETTLE, 0},
      {P_NEXT}, {P_SEEK, 10, 1000, 1}, {P_SETTLE, 0x02}, {P_SEEK, 1000, 1000, 1});
    S("player: a failed song the queue reached is skipped once shuffle gives it a next one", {P_LIST, 3, 1, 50}, {P_SETTLE, 0},
      {P_OVER}, {P_SETTLE, 0x04}, {P_SHUF, 0, 60}, {P_REP, 1}, {P_SHUF, 1, 61}, {P_SETTLE, 0});
    S("player: a failed song the queue reached is skipped once repeat all is on", {P_LIST, 3, 1, 50}, {P_SETTLE, 0}, {P_OVER},
      {P_SETTLE, 0x04}, {P_REP, 0}, {P_REP, 1}, {P_REP, 2}, {P_SETTLE, 0x04}, {P_SEEK, 10, 1000, 1}, {P_SETTLE, 0});
    S("player: a failed song the user chose is not skipped by a mode change", {P_LIST, 3, 1, 50}, {P_SETTLE, 0x02}, {P_REP, 2},
      {P_SHUF, 1, 60}, {P_SEEK, 10, 1000, 1});
    S("player: unplayable songs reached by the queue are skipped", {P_LIST, 6, 0, 50}, {P_SETTLE, 0}, {P_OVER}, {P_SETTLE, 0x0E},
      {P_OVER}, {P_SETTLE, 0x20});
    S("player: a song the user chose that cannot play is not skipped", {P_LIST, 6, 1, 50}, {P_SETTLE, 0x02}, {P_NEXT}, {P_SETTLE, 0x04},
      {P_NEXT}, {P_SETTLE, 0x00}, {P_PREV, 0, 44100}, {P_SETTLE, 0x04});
    S("player: under repeat all at most one lap of unplayable songs", {P_SETTINGS, 0, 2}, {P_LIST, 4, 0, 50}, {P_SETTLE, 0},
      {P_OVER}, {P_SETTLE, 0x0E}, {P_OVER}, {P_SETTLE, 0x0F}, {P_SETTLE, 0});
    S("player: all unplayable", {P_SETTINGS, 0, 2}, {P_LIST, 5, 2, 50}, {P_SETTLE, 0x1F}, {P_NEXT}, {P_SETTLE, 0x1F},
      {P_SETTINGS, 0, 0}, {P_LIST, 5, 0, 51}, {P_SETTLE, 0}, {P_OVER}, {P_SETTLE, 0x1F}, {P_REP, 2}, {P_LIST, 5, 0, 52}, {P_SETTLE, 0},
      {P_OVER}, {P_SETTLE, 0x1F});
    S("player: one lap under shuffle and repeat all", {P_SETTINGS, 1, 2}, {P_LIST, 6, 2, 50}, {P_SETTLE, 0}, {P_OVER},
      {P_SETTLE, 0x3B}, {P_OVER}, {P_SETTLE, 0x3F});
    S("player: one unplayable song under repeat one is skipped, not repeated", {P_SETTINGS, 0, 1}, {P_LIST, 3, 0, 50}, {P_SETTLE, 0},
      {P_OVER}, {P_SETTLE, 0x01}, {P_REP, 0}, {P_NEXT}, {P_SETTLE, 0}, {P_OVER}, {P_SETTLE, 0x04});
    S("player: a queue of one under every mode", {P_LIST, 1, 0, 50}, {P_SETTLE, 0}, {P_PREV, 44100 * 5, 44100}, {P_SETTLE, 0},
      {P_OVER}, {P_SETTINGS, 1, 2}, {P_LIST, 1, 0, 51}, {P_SETTLE, 0}, {P_OVER}, {P_SETTLE, 0}, {P_NEXT}, {P_SETTLE, 0x01}, {P_REP, 1},
      {P_OVER}, {P_SETTLE, 0});
    S("player: gapless handoffs follow the plan", {P_SETTINGS, 1, 2}, {P_LIST, 5, 0, 50}, {P_SETTLE, 0}, {PEEK}, {P_GAPLESS, 3},
      {PEEK}, {P_GAPLESS, 0}, {P_NEXT}, {P_SETTLE, 0}, {P_NEXT}, {P_SETTLE, 0}, {P_NEXT}, {P_SETTLE, 0}, {PEEK}, {P_SHUF, 0, 51},
      {P_GAPLESS, 4});
    S("player: shuffle toggled while playing, by the player", {P_LIST, 10, 4, 50}, {P_SETTLE, 0}, {P_SHUF, 1, 60}, {P_NEXT}, {P_SETTLE, 0},
      {P_SHUF, 1, 61}, {P_SHUF, 0, 62}, {P_NEXT}, {P_SETTLE, 0}, {P_SHUF, 1, 0}, {P_SHUF, 0, 0xFFFFFFFFu});

    for (int i = 0; i < 24; i++) {
        generated(i, false);
    }
    for (int i = 0; i < 24; i++) {
        generated(i, true);
    }
    printf("\n]}\n");
    return 0;
}
