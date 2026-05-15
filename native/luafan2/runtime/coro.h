#ifndef FAN2_RUNTIME_CORO_H
#define FAN2_RUNTIME_CORO_H
#include <lua.h>
int fan_coro_resume(lua_State *co, int nargs);
int fan_coro_park(lua_State *L);
void fan_coro_wake(lua_State *main_L, lua_State *co, int ref, int nargs);
void fan_unref_safe(lua_State *main_L, int ref);
lua_State *fan_coro_main(lua_State *L);
void fan_coro_register(lua_State *L);
#endif
