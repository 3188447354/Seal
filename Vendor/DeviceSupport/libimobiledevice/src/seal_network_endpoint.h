/* Seal network endpoint adaptation. Keep the advertised sockaddr immutable:
 * socket_connect_addr writes the requested service port into its argument. */
#ifndef SEAL_NETWORK_ENDPOINT_H
#define SEAL_NETWORK_ENDPOINT_H

#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <netinet/in.h>

static inline uint16_t seal_network_connection_endpoint(
    const struct sockaddr *advertised, uint16_t requested_port,
    struct sockaddr_storage *destination)
{
    uint16_t mapped_port = 0;
    memset(destination, 0, sizeof(*destination));
    if (advertised->sa_family == AF_INET) {
        memcpy(destination, advertised, sizeof(struct sockaddr_in));
        mapped_port = ntohs(((const struct sockaddr_in *)advertised)->sin_port);
    }
#ifdef AF_INET6
    else if (advertised->sa_family == AF_INET6) {
        memcpy(destination, advertised, sizeof(struct sockaddr_in6));
        mapped_port = ntohs(((const struct sockaddr_in6 *)advertised)->sin6_port);
    }
#endif
    /* Only the initial Lockdown port is mapped. AFC, heartbeat, installation
     * proxy and other StartService ports retain their device-provided values. */
    return requested_port == 62078 && mapped_port != 0 ? mapped_port : requested_port;
}

#endif
