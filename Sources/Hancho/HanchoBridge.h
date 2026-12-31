#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct HanchoSession HanchoSession;
typedef struct HanchoAPI HanchoAPI;
HanchoAPI * _Nonnull hancho_api_create(const uint8_t * _Nonnull namespaceBytes);
void hancho_api_destroy(HanchoAPI * _Nonnull api);
uint16_t hancho_api_start(HanchoAPI * _Nonnull api, uint16_t port, void * _Nonnull context,
                          void (* _Nonnull wake)(void * _Nonnull));
bool hancho_fritz_start(HanchoAPI * _Nonnull api, bool debug, void * _Nonnull context,
                        void (* _Nonnull wake)(void * _Nonnull), bool (* _Nonnull verify)(int));
void hancho_fritz_stop(HanchoAPI * _Nonnull api);
void hancho_api_stop(HanchoAPI * _Nonnull api);
void hancho_api_authorize(HanchoAPI * _Nonnull api, uint64_t client, const uint8_t * _Nonnull digest);
void hancho_api_revoke(HanchoAPI * _Nonnull api, uint64_t client);
size_t hancho_api_depth(HanchoAPI * _Nonnull api);
uint64_t hancho_api_reserve(HanchoAPI * _Nonnull api, uint64_t * _Nonnull client);
void hancho_api_interrupt(HanchoAPI * _Nonnull api);
void hancho_api_finish(HanchoAPI * _Nonnull api, uint64_t ticket);

void hancho_codex_config(const uint8_t * _Nonnull input, size_t len,
                         void * _Nonnull context,
                         void (* _Nonnull emit)(void * _Nonnull, const uint8_t * _Nonnull, size_t));

const char * _Nonnull hancho_catalog(void);
const char * _Nonnull hancho_checkpoints(void);
uint64_t hancho_bundled_catalog_version(void);
uint64_t hancho_apply_catalog(HanchoSession * _Nonnull session, const uint8_t * _Nullable input, size_t len);
HanchoSession * _Nonnull hancho_create(HanchoAPI * _Nonnull api);
void hancho_destroy(HanchoSession * _Nonnull session);
void hancho_request(
    HanchoSession * _Nonnull session,
    const uint8_t * _Nullable input, size_t len,
    void * _Nonnull context,
    void (* _Nonnull emit)(void * _Nonnull, const uint8_t * _Nonnull, size_t),
    bool (* _Nonnull cancelled)(void * _Nonnull)
);
