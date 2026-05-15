#ifndef FAN2_RUNTIME_LOOP_H
#define FAN2_RUNTIME_LOOP_H
#include <event2/event.h>
#include <event2/dns.h>
struct event_base *fan_loop_base(void);
struct evdns_base *fan_loop_dnsbase(void);
struct event_base *fan_loop_current_base(void);
int fan_loop_run(void);
void fan_loop_break(void);
int fan_loop_is_running(void);
void fan_loop_cleanup(void);
int fan_loop_reinit_after_fork(void);
#endif
