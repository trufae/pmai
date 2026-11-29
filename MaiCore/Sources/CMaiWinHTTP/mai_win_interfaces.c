#include "mai_winhttp.h"

#ifdef _WIN32
#include <winsock2.h>
#include <iphlpapi.h>
#include <stdlib.h>

void mai_win_visit_ipv4(void *context, MaiWinIPv4Visitor visit) {
  ULONG size = 15000;
  const ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST
      | GAA_FLAG_SKIP_DNS_SERVER | GAA_FLAG_INCLUDE_GATEWAYS;
  for (int attempt = 0; attempt < 3; attempt++) {
    IP_ADAPTER_ADDRESSES *adapters = malloc(size);
    if (!adapters) return;
    ULONG status = GetAdaptersAddresses(AF_INET, flags, NULL, adapters, &size);
    if (status == ERROR_BUFFER_OVERFLOW) {
      free(adapters);
      continue;
    }
    if (status == NO_ERROR) {
      for (IP_ADAPTER_ADDRESSES *adapter = adapters; adapter; adapter = adapter->Next) {
        if (adapter->OperStatus != IfOperStatusUp || adapter->IfType == IF_TYPE_SOFTWARE_LOOPBACK) {
          continue;
        }
        int priority = adapter->IfType == IF_TYPE_ETHERNET_CSMACD
            || adapter->IfType == IF_TYPE_IEEE80211 ? 0 : 2;
        if (!adapter->FirstGatewayAddress) priority++;
        for (IP_ADAPTER_UNICAST_ADDRESS *item = adapter->FirstUnicastAddress; item; item = item->Next) {
          const SOCKADDR *address = item->Address.lpSockaddr;
          if (!address || address->sa_family != AF_INET || item->OnLinkPrefixLength > 32) continue;
          const uint8_t *bytes = (const uint8_t *)&((const SOCKADDR_IN *)address)->sin_addr;
          uint32_t ip = (uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16
              | (uint32_t)bytes[2] << 8 | bytes[3];
          visit(context, ip, item->OnLinkPrefixLength, priority + (ip >> 16 == 0xa9fe ? 4 : 0));
        }
      }
    }
    free(adapters);
    return;
  }
}
#endif
