//
//  ADBDaemonRecovery.mm
//  Scrcpy Remote
//
//  Recovers the in-process ADB server smartsocket listener when iOS/iPadOS
//  reclaims backgrounded listening sockets while the app is suspended.
//
//  Root cause solved:
//  Upstream `adb_client.cpp` caches `adb_check_server_version()` behind
//  `static std::once_flag once`, so after iPadOS reclaims `tcp:25037` in the
//  background, every subsequent `adb connect` / `adb pair` / `adb devices`
//  fails forever with `error: cannot connect to daemon at tcp:25037: Connection refused`
//  until the user force-quits the entire process.
//
//  Recovery strategy:
//  1. Fast path (zero thread teardown / zero UAF): dispatch `close_smartsockets()`
//     + `install_listener("tcp:<port>", "*smartsocket*", ...)` + `enable_server_sockets()`
//     onto the live `fdevent_loop` thread via `fdevent_run_on_looper`.
//  2. Fallback path (if the old looper thread actually exited): clear stale
//     listeners and relaunch the server thread via `launch_server(...)`.
//

#import <Foundation/Foundation.h>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <chrono>

struct atransport;

enum InstallStatus {
    INSTALL_STATUS_OK = 0,
    INSTALL_STATUS_INTERNAL_ERROR = -1,
    INSTALL_STATUS_CANNOT_BIND = -2,
    INSTALL_STATUS_CANNOT_REBIND = -3,
    INSTALL_STATUS_LISTENER_NOT_FOUND = -4,
};

// Exported C++ symbols from `libadb-full.a`
extern void adb_set_socket_spec(const char *socket_spec);
extern void close_smartsockets();
extern void enable_server_sockets();
extern void clear_listener_list();
extern void fdevent_run_on_looper(std::function<void()> fn);
extern InstallStatus install_listener(const std::string &local_name,
                                      const char *connect_to,
                                      atransport *transport,
                                      int flags,
                                      int *resolved_tcp_port,
                                      std::string *error);
extern int launch_server(const std::string &socket_spec, const char *one_device);

static void adb_update_client_port_spec(int port) {
    // Keep persistent storage for `adb_set_socket_spec` (upstream stores raw `const char*`).
    static std::mutex specMutex;
    static std::string activeSpec;
    std::lock_guard<std::mutex> lock(specMutex);

    std::string portStr = std::to_string(port);
    setenv("ANDROID_ADB_SERVER_PORT", portStr.c_str(), 1);
    activeSpec = "tcp:" + portStr;
    adb_set_socket_spec(activeSpec.c_str());
}

extern "C" int adb_recover_local_daemon_on_port(int port) {
    if (port <= 0 || port > 65535) {
        return -1;
    }

    const std::string spec = "tcp:" + std::to_string(port);
    const char *envPrevPort = getenv("ANDROID_ADB_SERVER_PORT");
    const std::string prevSpec = (envPrevPort && envPrevPort[0] != '\0')
        ? ("tcp:" + std::string(envPrevPort))
        : spec;

    // Tier 1: Hot-rebind the smartsocket directly on the running fdevent_loop thread.
    struct RebindState {
        std::mutex mu;
        std::condition_variable cv;
        bool completed = false;
        bool succeeded = false;
        std::string error;
    };
    auto state = std::make_shared<RebindState>();

    try {
        fdevent_run_on_looper([state, spec, prevSpec]() {
            bool ok = false;
            std::string err;
            try {
                close_smartsockets();
                InstallStatus status = install_listener(
                    spec,
                    "*smartsocket*",
                    nullptr,
                    0, // immediately enabled
                    nullptr,
                    &err
                );
                if (status == INSTALL_STATUS_OK) {
                    enable_server_sockets();
                    ok = true;
                } else if (prevSpec != spec) {
                    // Roll back previous listener spec so we never strand an active server without a smartsocket.
                    std::string rollbackErr;
                    if (install_listener(prevSpec, "*smartsocket*", nullptr, 0, nullptr, &rollbackErr) == INSTALL_STATUS_OK) {
                        enable_server_sockets();
                    }
                }
            } catch (const std::exception &e) {
                err = e.what() ? e.what() : "std::exception";
            } catch (...) {
                err = "unknown C++ exception";
            }

            {
                std::lock_guard<std::mutex> lk(state->mu);
                state->succeeded = ok;
                state->error = err;
                state->completed = true;
            }
            state->cv.notify_all();
        });

        // Allow generous headroom (1500ms) for a waking iOS fdevent_loop before resorting to Tier 2.
        std::unique_lock<std::mutex> lk(state->mu);
        bool finished = state->cv.wait_for(lk, std::chrono::milliseconds(1500), [&state]() {
            return state->completed;
        });

        if (finished && state->succeeded) {
            adb_update_client_port_spec(port);
            NSLog(@"✅ [ADBDaemonRecovery] Hot-rebound local ADB smartsocket on %s", spec.c_str());
            return 0;
        }

        if (finished) {
            NSLog(@"⚠️ [ADBDaemonRecovery] Hot-rebind on %s failed: %s", spec.c_str(), state->error.c_str());
            return -2;
        }
    } catch (const std::exception &e) {
        NSLog(@"⚠️ [ADBDaemonRecovery] fdevent_run_on_looper threw: %s", e.what());
    } catch (...) {
        NSLog(@"⚠️ [ADBDaemonRecovery] fdevent_run_on_looper threw unknown exception");
    }

    // Tier 2: Old looper thread did not respond within 1500ms (likely exited). Relaunch cleanly.
    NSLog(@"⚠️ [ADBDaemonRecovery] fdevent_loop unresponsive for 1500ms; relaunching local ADB server on %s", spec.c_str());
    try {
        clear_listener_list();
        adb_update_client_port_spec(port);
        int rc = launch_server(spec, nullptr);
        if (rc == 0) {
            NSLog(@"✅ [ADBDaemonRecovery] Relaunched local ADB server thread on %s", spec.c_str());
            return 0;
        }
        NSLog(@"❌ [ADBDaemonRecovery] launch_server(%s) returned %d", spec.c_str(), rc);
        return -3;
    } catch (const std::exception &e) {
        NSLog(@"❌ [ADBDaemonRecovery] launch_server threw: %s", e.what());
        return -4;
    } catch (...) {
        NSLog(@"❌ [ADBDaemonRecovery] launch_server threw unknown exception");
        return -5;
    }
}
