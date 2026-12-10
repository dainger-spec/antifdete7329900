#include "LumenLwIP.h"
#include "lwip/netif.h"
#include "netif/ppp/ppp_impl.h"

#include <string.h>

/* A single connection in the tunnel helper's own lwIP instance.
 * The GRE driver owns all I/O, ordering and teardown. */
static struct netif interface;
static ppp_pcb *session;
static lumen_net_output send_frame;
static lumen_ppp_status report;
static char username[MAXNAMELEN];
static char password[MAXSECRETLEN];
static int suppress_status;

enum { frame_max = 1600, link_mtu = 1400 };

static void start_link(ppp_pcb *pcb, void *context) {
    LWIP_UNUSED_ARG(context);
    ppp_start(pcb);
}

static void end_link(ppp_pcb *pcb, void *context) {
    LWIP_UNUSED_ARG(context);
    ppp_link_end(pcb);
}

static err_t free_link(ppp_pcb *pcb, void *context) {
    LWIP_UNUSED_ARG(pcb);
    LWIP_UNUSED_ARG(context);
    return ERR_OK;
}

/* Control packets from lwIP include the HDLC address and control bytes. GRE
 * does not require them. The PPP write callback takes ownership of the pbuf. */
static err_t write_control(ppp_pcb *pcb, void *context, struct pbuf *packet) {
    LWIP_UNUSED_ARG(pcb);
    uint8_t frame[frame_max];
    size_t count = packet->tot_len >= 2 ? packet->tot_len - 2 : 0;
    err_t result = ERR_BUF;
    if (send_frame && count >= 2 && count <= sizeof frame &&
        pbuf_copy_partial(packet, frame, (uint16_t)count, 2) == count) {
        send_frame(context, frame, count);
        result = ERR_OK;
    }
    pbuf_free(packet);
    return result;
}

static err_t write_network(ppp_pcb *pcb, void *context, struct pbuf *packet, u_short protocol) {
    LWIP_UNUSED_ARG(pcb);
    uint8_t frame[frame_max];
    size_t count = packet->tot_len;
    if (!send_frame || count > sizeof frame - 2) return ERR_BUF;
    frame[0] = (uint8_t)(protocol >> 8);
    frame[1] = (uint8_t)protocol;
    if (pbuf_copy_partial(packet, frame + 2, (uint16_t)count, 0) != count) return ERR_BUF;
    send_frame(context, frame, count + 2);
    return ERR_OK;
}

static const struct link_callbacks callbacks = {
    .connect = start_link,
    .disconnect = end_link,
    .free = free_link,
    .write = write_control,
    .netif_output = write_network,
};

static void changed(ppp_pcb *pcb, int error, void *context) {
    if (!report || suppress_status) return;
    if (error != PPPERR_NONE) {
        report(context, error, 0, NULL, NULL);
        return;
    }
    if (!pcb->if4_up) return;
    uint8_t address[4], dns[8];
    memcpy(address, &netif_ip4_addr(pcb->netif)->addr, sizeof address);
    memcpy(dns, pcb->ipcp_gotoptions.dnsaddr, sizeof dns);
    report(context, 0, pcb->netif->mtu, address, dns);
}

static void erase(void *pointer, size_t count) {
    volatile uint8_t *bytes = pointer;
    while (count--) *bytes++ = 0;
}

int lumen_ppp_start(const char *user, const char *secret, int require_mppe,
                    lumen_net_output output, lumen_ppp_status status, void *context) {
    if (session || !user || !secret || !output || !status) return 0;
    size_t user_bytes = strnlen(user, sizeof username);
    size_t password_bytes = strnlen(secret, sizeof password);
    if (user_bytes == 0 || user_bytes == sizeof username ||
        password_bytes == 0 || password_bytes == sizeof password) return 0;

    lumen_net_start(NULL, NULL, link_mtu);
    netif_set_default(NULL);
    session = ppp_new(&interface, &callbacks, context, changed, context);
    if (!session) return 0;
    memcpy(username, user, user_bytes + 1);
    memcpy(password, secret, password_bytes + 1);
    send_frame = output;
    report = status;
    unsigned auth = PPPAUTHTYPE_MSCHAP_V2;
    if (!require_mppe) auth |= PPPAUTHTYPE_PAP | PPPAUTHTYPE_CHAP;
    ppp_set_auth(session, (uint8_t)auth, username, password);
    ppp_set_mppe(session, require_mppe ? PPP_MPPE_ENABLE | PPP_MPPE_REFUSE_40 : PPP_MPPE_DISABLE);
    ppp_set_usepeerdns(session, 1);
    ppp_set_neg_pcomp(session, 0);
    ppp_set_neg_asyncmap(session, 0);
    session->lcp_wantoptions.mru = link_mtu;
    session->lcp_allowoptions.mru = link_mtu;
    session->settings.lcp_echo_interval = 10;
    session->settings.lcp_echo_fails = 3;
    netif_set_default(&interface);
    if (ppp_connect(session, 0) == ERR_OK) return 1;
    lumen_ppp_stop();
    return 0;
}

void lumen_ppp_input(const uint8_t *frame, size_t length) {
    if (!session || session->phase < PPP_PHASE_ESTABLISH ||
        session->phase > PPP_PHASE_TERMINATE || !frame || length < 2 || length > frame_max) return;
    if (frame[0] == 0xff && frame[1] == 0x03) {
        frame += 2;
        length -= 2;
    }
    if (!length) return;

    /* Accept the compressed one-byte protocol form from older peers. lwIP
     * expects the uncompressed two-byte field at its PPP input. */
    uint8_t normalized[frame_max + 1];
    if (frame[0] & 1) {
        normalized[0] = 0;
        memcpy(normalized + 1, frame, length);
        frame = normalized;
        length++;
    }
    if (length < 2 || !(frame[1] & 1)) return;
    struct pbuf *packet = pbuf_alloc(PBUF_RAW, (uint16_t)length, PBUF_RAM);
    if (!packet) return;
    if (pbuf_take(packet, frame, (uint16_t)length) != ERR_OK) {
        pbuf_free(packet);
        return;
    }
    ppp_input(session, packet);
}

void lumen_ppp_stop(void) {
    if (!session) return;
    suppress_status = 1;
    send_frame = NULL;
    netif_set_default(NULL);
    ppp_close(session, 1);
    if (ppp_free(session) == ERR_OK) session = NULL;
    report = NULL;
    erase(username, sizeof username);
    erase(password, sizeof password);
    suppress_status = 0;
}
