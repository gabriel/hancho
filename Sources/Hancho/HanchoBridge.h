#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct HanchoSession HanchoSession;
const char * _Nonnull hancho_catalog(void);
uint64_t hancho_bundled_catalog_version(void);
uint64_t hancho_apply_catalog(HanchoSession * _Nonnull session, const uint8_t * _Nullable input, size_t len);
HanchoSession * _Nonnull hancho_create(void);
void hancho_destroy(HanchoSession * _Nonnull session);
void hancho_request(
    HanchoSession * _Nonnull session,
    const uint8_t * _Nullable input, size_t len,
    void * _Nonnull context,
    void (* _Nonnull emit)(void * _Nonnull, const uint8_t * _Nonnull, size_t),
    bool (* _Nonnull cancelled)(void * _Nonnull)
);
