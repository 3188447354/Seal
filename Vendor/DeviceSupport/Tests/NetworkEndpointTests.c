#include <assert.h>
#include <arpa/inet.h>
#include <stdio.h>
#include <unistd.h>
#include "../libimobiledevice/src/seal_network_endpoint.h"

static void check_family(int family)
{
    struct sockaddr_storage advertised = {0}, copy;
    struct sockaddr *source = (struct sockaddr *)&advertised;
    source->sa_family = family;
    if (family == AF_INET) {
        struct sockaddr_in *v4 = (struct sockaddr_in *)source;
        v4->sin_len = sizeof(*v4);
        inet_pton(AF_INET, "127.0.0.1", &v4->sin_addr);
    } else {
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)source;
        v6->sin6_len = sizeof(*v6);
        v6->sin6_scope_id = 17;
        inet_pton(AF_INET6, "fe80::123", &v6->sin6_addr);
    }
    for (unsigned int port = 1; port <= 65535; port++) {
        if (family == AF_INET) ((struct sockaddr_in *)source)->sin_port = htons(port);
        else ((struct sockaddr_in6 *)source)->sin6_port = htons(port);
        assert(seal_network_connection_endpoint(source, 62078, &copy) == port);
        assert(memcmp(&advertised, &copy, sizeof(copy)) == 0);
        /* Simulate socket_connect_addr mutating its argument for another service. */
        if (family == AF_INET) ((struct sockaddr_in *)&copy)->sin_port = htons(12345);
        else ((struct sockaddr_in6 *)&copy)->sin6_port = htons(12345);
        assert(seal_network_connection_endpoint(source, 12345, &copy) == 12345);
        assert(seal_network_connection_endpoint(source, 62078, &copy) == port);
    }
    /* Every device-returned service port must remain unchanged. */
    for (unsigned int requested = 1; requested <= 65535; requested++) {
        assert(seal_network_connection_endpoint(source, requested, &copy)
            == (requested == 62078 ? 65535 : requested));
    }
    if (family == AF_INET) ((struct sockaddr_in *)source)->sin_port = 0;
    else ((struct sockaddr_in6 *)source)->sin6_port = 0;
    assert(seal_network_connection_endpoint(source, 62078, &copy) == 62078);
}

int main(void)
{
    check_family(AF_INET);
    check_family(AF_INET6);
    /* Prove the mapped port can reach a real TCP listener, not just round-trip integers. */
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    assert(listener >= 0);
    struct sockaddr_in address = { .sin_len = sizeof(address), .sin_family = AF_INET };
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    assert(bind(listener, (struct sockaddr *)&address, sizeof(address)) == 0);
    assert(listen(listener, 1) == 0);
    socklen_t size = sizeof(address);
    assert(getsockname(listener, (struct sockaddr *)&address, &size) == 0);
    struct sockaddr_storage destination;
    uint16_t port = seal_network_connection_endpoint((struct sockaddr *)&address, 62078, &destination);
    assert(port == ntohs(address.sin_port));
    int client = socket(AF_INET, SOCK_STREAM, 0);
    assert(client >= 0);
    ((struct sockaddr_in *)&destination)->sin_port = htons(port);
    assert(connect(client, (struct sockaddr *)&destination, sizeof(address)) == 0);
    int accepted = accept(listener, NULL, NULL);
    assert(accepted >= 0);
    close(accepted); close(client); close(listener);
    puts("PASS: IPv4/IPv6 ports 1..65535, service-port isolation, immutable endpoint, default fallback and live TCP mapping");
    return 0;
}
