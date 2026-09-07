// Exercise the real cache/decoder against a fake read-only SMC transport.
#include <IOKit/IOKitLib.h>
#include <assert.h>
#include <stdio.h>

static kern_return_t fake_call(mach_port_t, uint32_t, const void *, size_t, void *, size_t *);
static kern_return_t fake_close(io_connect_t port) { (void)port; return KERN_SUCCESS; }
#define IOConnectCallStructMethod fake_call
#define IOServiceClose fake_close
#include "../FauxFan/SMC.c"

static int metadata_calls, value_calls;
static bool fail_metadata, fail_value;
static float temperature = 55;

static kern_return_t fake_call(mach_port_t port, uint32_t selector, const void *bytes,
                               size_t size, void *result, size_t *result_size) {
    (void)port;
    assert(selector == 2 && size == sizeof(Message) && *result_size == sizeof(Message));
    const Message *input = bytes;
    Message *output = result;
    memset(output, 0, sizeof(*output));
    if (input->command == 9) {
        metadata_calls++;
        if (fail_metadata) return KERN_FAILURE;
        output->info.size = 4;
        output->info.type = code("flt ");
        output->info.attributes = 7;
    } else {
        assert(input->command == 5);
        assert(input->info.size == 4 && input->info.type == code("flt ") && input->info.attributes == 7);
        value_calls++;
        if (fail_value) return KERN_FAILURE;
        memcpy(output->bytes, &temperature, sizeof(temperature));
    }
    return KERN_SUCCESS;
}

int main(void) {
    connection = 1;
    assert(ff_smc_read("Tp01") == 55);
    assert(metadata_calls == 1 && value_calls == 1);
    temperature = 64;
    assert(ff_smc_read("Tp01") == 64);
    assert(metadata_calls == 1 && value_calls == 2); // Cache metadata, never temperatures.
    assert(ff_smc_read("Tp05") == 64 && metadata_calls == 2);
    fail_value = true;
    assert(isnan(ff_smc_read("Tp01"))); // Never return a stale successful sample.
    fail_value = false;
    ff_smc_close();
    assert(metadata_count == 0 && isnan(ff_smc_read("Tp01")));
    connection = 1;
    assert(ff_smc_read("Tp01") == 64 && metadata_calls == 3);
    fail_metadata = true;
    assert(isnan(ff_smc_read("Tp09")) && metadata_calls == 4);
    fail_metadata = false;
    assert(ff_smc_read("Tp09") == 64 && metadata_calls == 5); // Failed lookups retry.
    for (int i = 0; i < 40; i++) {
        char key[5];
        snprintf(key, sizeof(key), "T%03d", i);
        assert(ff_smc_read(key) == 64);
    }
    assert(metadata_count == 32); // Full cache remains bounded; uncached keys still work.
    ff_smc_close();
    puts("Passed SMC cache checks: live values, reuse, reconnect, failures, and capacity. No hardware accessed.");
}
