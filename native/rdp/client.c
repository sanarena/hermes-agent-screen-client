// Each session is owned by a Dart worker isolate. FreeRDP runs the clipboard
// channel on a separate thread. Only clipboard buffers cross that boundary.
#include <freerdp/channels/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/codec/color.h>
#include <freerdp/error.h>
#include <freerdp/event.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <limits.h>
#include <openssl/pem.h>
#include <winpr/synch.h>
#ifdef _WIN32
#define EXPORT __declspec(dllexport)
#define strcasecmp _stricmp
#else
#include <strings.h>

#define EXPORT __attribute__((visibility("default"), used))
#endif
#define MAX_PIXELS (4096 * 2160)
#define TEXT_LIMIT (2 * 1024 * 1024)
extern VIRTUALCHANNELENTRYEX cliprdr_VirtualChannelEntryEx;
typedef struct {
  rdpContext base;
  char expected[65], actual[65];
  const char *error;
  UINT32 failure;
  int left, top, right, bottom;
  int shape[4], cursor;
  BYTE *pointer;
  CRITICAL_SECTION lock;
  CliprdrClientContext *clip;
  BYTE *outgoing, *incoming, *delivered;
  UINT32 sent, received;
  BOOL request;
} Screen;

static int verify(freerdp *f, const BYTE *pem, size_t length, const char *host,
                  UINT16 port, DWORD flags) {
  Screen *s = (Screen *)f->context;
  if (length > INT_MAX ||
      flags & (VERIFY_CERT_FLAG_REDIRECT | VERIFY_CERT_FLAG_GATEWAY))
    return -1;
  BIO *bio = BIO_new_mem_buf(pem, (int)length);
  X509 *cert = bio ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
  BIO_free(bio);
  unsigned char buf[EVP_MAX_MD_SIZE];
  unsigned int n = 0;
  int ok = cert && X509_digest(cert, EVP_sha256(), buf, &n) && n == 32;
  X509_free(cert);
  if (!ok)
    return -1;
  for (unsigned i = 0; i < n; i++)
    snprintf(s->actual + i * 2, 3, "%02x", buf[i]);
  return s->expected[0] && strcmp(s->expected, s->actual) == 0;
}

static BOOL begin(rdpContext *ctx) {
  ctx->gdi->primary->hdc->hwnd->invalid->null = TRUE;
  return TRUE;
}
static BOOL end(rdpContext *ctx) {
  Screen *s = (Screen *)ctx;
  HGDI_RGN r = ctx->gdi->primary->hdc->hwnd->invalid;
  if (r->null || r->w <= 0 || r->h <= 0)
    return TRUE;
  if (r->x < 0 || r->y < 0 || r->x > ctx->gdi->width - r->w ||
      r->y > ctx->gdi->height - r->h)
    return FALSE;
  if (!s->right || s->left > r->x)
    s->left = r->x;
  if (!s->bottom || s->top > r->y)
    s->top = r->y;
  if (s->right < r->x + r->w)
    s->right = r->x + r->w;
  if (s->bottom < r->y + r->h)
    s->bottom = r->y + r->h;
  return TRUE;
}
static BOOL size_ok(rdpContext *ctx) {
  UINT32 w = freerdp_settings_get_uint32(ctx->settings, FreeRDP_DesktopWidth);
  UINT32 h = freerdp_settings_get_uint32(ctx->settings, FreeRDP_DesktopHeight);
  return w && h && w <= 8192 && h <= 8192 && w * h <= MAX_PIXELS;
}
static BOOL resize(rdpContext *ctx) {
  if (!size_ok(ctx))
    return FALSE;
  Screen *s = (Screen *)ctx;
  s->left = s->top = 0;
  s->right = freerdp_settings_get_uint32(ctx->settings, FreeRDP_DesktopWidth);
  s->bottom = freerdp_settings_get_uint32(ctx->settings, FreeRDP_DesktopHeight);
  return gdi_resize(ctx->gdi, s->right, s->bottom);
}
static BOOL shape(rdpContext *c, rdpPointer *p) {
  Screen *s = (Screen *)c;
  if (!p->width || !p->height || p->width > 384 || p->height > 384 ||
      !p->xorMaskData)
    return TRUE;
  BYTE *buf = calloc(p->width * p->height, 4);
  if (!buf)
    return FALSE;
  if (!freerdp_image_copy_from_pointer_data(
          buf, PIXEL_FORMAT_RGBA32, p->width * 4, 0, 0, p->width, p->height,
          p->xorMaskData, p->lengthXorMask, p->andMaskData, p->lengthAndMask,
          p->xorBpp, &c->gdi->palette)) {
    free(buf);
    return TRUE;
  }
  free(s->pointer);
  s->pointer = buf;
  s->shape[0] = p->width;
  s->shape[1] = p->height;
  s->shape[2] = p->xPos;
  s->shape[3] = p->yPos;
  s->cursor = 2;
  return TRUE;
}
static BOOL hide(rdpContext *ctx) {
  ((Screen *)ctx)->cursor = 3;
  return TRUE;
}
static BOOL arrow(rdpContext *ctx) {
  ((Screen *)ctx)->cursor = 4;
  return TRUE;
}
static BOOL connected(freerdp *f) {
  rdpContext *c = f->context;
  if (!size_ok(c) || !gdi_init(f, PIXEL_FORMAT_RGBA32))
    return FALSE;
  c->update->BeginPaint = begin;
  c->update->EndPaint = end;
  c->update->DesktopResize = resize;
  rdpPointer p = *c->graphics->Pointer_Prototype;
  p.Set = shape;
  p.SetNull = hide;
  p.SetDefault = arrow;
  graphics_register_pointer(c->graphics, &p);
  return TRUE;
}

static UINT ready(CliprdrClientContext *c, const CLIPRDR_MONITOR_READY *ev) {
  CLIPRDR_GENERAL_CAPABILITY_SET set = {
      CB_CAPSTYPE_GENERAL, CB_CAPSTYPE_GENERAL_LEN, CB_CAPS_VERSION_2,
      CB_USE_LONG_FORMAT_NAMES};
  CLIPRDR_CAPABILITIES caps = {.common.msgType = CB_CLIP_CAPS,
                               .cCapabilitiesSets = 1,
                               .capabilitySets =
                                   (CLIPRDR_CAPABILITY_SET *)&set};
  UINT rc = c->ClientCapabilities(c, &caps);
  CLIPRDR_FORMAT_LIST list = {
      .common.msgType = CB_FORMAT_LIST,
  };
  return rc ? rc : c->ClientFormatList(c, &list);
}
static UINT formats(CliprdrClientContext *c, const CLIPRDR_FORMAT_LIST *list) {
  Screen *s = c->custom;
  CLIPRDR_FORMAT_LIST_RESPONSE ack = {.common.msgType = CB_FORMAT_LIST_RESPONSE,
                                      .common.msgFlags = CB_RESPONSE_OK};
  UINT rc = c->ClientFormatListResponse(c, &ack);
  if (rc)
    return rc;
  for (UINT32 i = 0; i < list->numFormats; i++) {
    if (list->formats[i].formatId != CF_UNICODETEXT)
      continue;
    EnterCriticalSection(&s->lock);
    BOOL want = s->request;
    LeaveCriticalSection(&s->lock);
    if (want) {
      CLIPRDR_FORMAT_DATA_REQUEST req = {.common.msgType =
                                             CB_FORMAT_DATA_REQUEST,
                                         .requestedFormatId = CF_UNICODETEXT};
      return c->ClientFormatDataRequest(c, &req);
    }
    break;
  }
  return 0;
}
static UINT receive_text(CliprdrClientContext *c,
                         const CLIPRDR_FORMAT_DATA_RESPONSE *r) {
  Screen *s = c->custom;
  UINT32 len = r->common.dataLen;
  if (!r->requestedFormatData || len < 2 || len > TEXT_LIMIT || len % 2 ||
      r->common.msgFlags & CB_RESPONSE_FAIL)
    return 0;
  BYTE *buf = malloc(len);
  if (!buf)
    return 0;
  memcpy(buf, r->requestedFormatData, len);
  EnterCriticalSection(&s->lock);
  if (!s->request) {
    LeaveCriticalSection(&s->lock);
    free(buf);
    return 0;
  }
  free(s->incoming);
  s->incoming = buf;
  s->received = len;
  LeaveCriticalSection(&s->lock);
  return 0;
}
static UINT send_text(CliprdrClientContext *c,
                      const CLIPRDR_FORMAT_DATA_REQUEST *req) {
  Screen *s = c->custom;
  CLIPRDR_FORMAT_DATA_RESPONSE res = {.common.msgType = CB_FORMAT_DATA_RESPONSE,
                                      .common.msgFlags = CB_RESPONSE_FAIL};
  EnterCriticalSection(&s->lock);
  if (req->requestedFormatId == CF_UNICODETEXT && s->outgoing) {
    res.common.msgFlags = CB_RESPONSE_OK;
    res.common.dataLen = s->sent;
    res.requestedFormatData = s->outgoing;
  }
  UINT rc = c->ClientFormatDataResponse(c, &res);
  LeaveCriticalSection(&s->lock);
  return rc;
}
static void channel(void *ctx, const ChannelConnectedEventArgs *ev) {
  if (strcmp(ev->name, "cliprdr") || !ev->pInterface)
    return;
  Screen *s = ctx;
  CliprdrClientContext *c = ev->pInterface;
  s->clip = c;
  c->custom = s;
  c->MonitorReady = ready;
  c->ServerFormatList = formats;
  c->ServerFormatDataResponse = receive_text;
  c->ServerFormatDataRequest = send_text;
}
static void unchannel(void *ctx, const ChannelDisconnectedEventArgs *ev) {
  if (!strcmp(ev->name, "cliprdr"))
    ((Screen *)ctx)->clip = NULL;
}
static BOOL channels(freerdp *f) {
  rdpContext *c = f->context;
  return freerdp_channels_client_load_ex(c->channels, c->settings,
                                         cliprdr_VirtualChannelEntryEx,
                                         c->settings) == 0;
}
static void cleanup(freerdp *f) {
  if (f->context->gdi)
    gdi_free(f);
}

// Wire values are shared with RdpSignIn. Never retry a rejected password
// with another security mode. TLS and the certificate pin apply to all modes.
enum SignIn { NEGOTIATE = 0, TLS_PASSWORD = 1, WINDOWS_SCREEN = 2 };

static Screen *attempt(const char *host, int port, const char *user,
                       const char *domain, const char *pass, const char *pin,
                       int mode) {
  freerdp *f = freerdp_new();
  if (!f)
    return NULL;
  f->ContextSize = sizeof(Screen);
  if (!freerdp_context_new(f)) {
    freerdp_free(f);
    return NULL;
  }
  Screen *s = (Screen *)f->context;
  InitializeCriticalSection(&s->lock);
  s->error = "Could not configure Remote Desktop.";
  if (mode < NEGOTIATE || mode > WINDOWS_SCREEN || (*pin && strlen(pin) != 64))
    return s;
  memcpy(s->expected, pin, strlen(pin) + 1);
  rdpSettings *cfg = f->context->settings;
#define BOOL_OPT(k, v)                                                         \
  if (!freerdp_settings_set_bool(cfg, FreeRDP_##k, v))                         \
  return s
#define NUM_OPT(k, v)                                                          \
  if (!freerdp_settings_set_uint32(cfg, FreeRDP_##k, v))                       \
  return s
#define STR_OPT(k, v)                                                          \
  if (!freerdp_settings_set_string(cfg, FreeRDP_##k, v))                       \
  return s
  STR_OPT(ServerHostname, host);
  NUM_OPT(ServerPort, port);
  // FreeRDP enables automatic logon when both pointers are non-null,
  // even when the strings are empty. Omit them for interactive sign-in.
  if (mode != WINDOWS_SCREEN) {
    STR_OPT(Username, user);
    STR_OPT(Domain, domain);
    STR_OPT(Password, pass);
  }
  BOOL_OPT(ExternalCertificateManagement, TRUE);
  BOOL_OPT(RdpSecurity, FALSE);
  BOOL_OPT(TlsSecurity, TRUE);
  // HYBRID_EX can still select CredSSP if only NlaSecurity is cleared.
  BOOL_OPT(NlaSecurity, mode == NEGOTIATE);
  BOOL_OPT(ExtSecurity, mode == NEGOTIATE);
  BOOL_OPT(AutoLogonEnabled, mode != WINDOWS_SCREEN);
  BOOL_OPT(SoftwareGdi, TRUE);
  BOOL_OPT(SupportGraphicsPipeline, FALSE);
  BOOL_OPT(RemoteFxCodec, TRUE);
  BOOL_OPT(NSCodec, TRUE);
  BOOL_OPT(RedirectClipboard, TRUE);
  NUM_OPT(ClipboardFeatureMask,
          CLIPRDR_FLAG_LOCAL_TO_REMOTE | CLIPRDR_FLAG_REMOTE_TO_LOCAL);
  BOOL_OPT(AudioPlayback, FALSE);
  BOOL_OPT(AudioCapture, FALSE);
  NUM_OPT(TcpConnectTimeout, 7500);
  NUM_OPT(ColorDepth, 32);
  NUM_OPT(DesktopWidth, 1600);
  NUM_OPT(DesktopHeight, 1000);
  f->PostConnect = connected;
  f->PostDisconnect = cleanup;
  f->VerifyX509Certificate = verify;
  f->LoadChannels = channels;
  PubSub_SubscribeChannelConnected(f->context->pubSub, channel);
  PubSub_SubscribeChannelDisconnected(f->context->pubSub, unchannel);
  if (!freerdp_connect(f)) {
    if (s->actual[0] && strcmp(s->actual, s->expected) != 0) {
      s->error = *pin ? "RDP certificate changed. Verify the host before "
                        "removing and adding it again."
                      : s->actual;
    } else {
      const UINT32 code = freerdp_get_last_error(f->context);
      s->failure = code;
      const char *reason = freerdp_get_last_error_string(code);
      if (code == FREERDP_ERROR_CONNECT_LOGON_FAILURE ||
          code == FREERDP_ERROR_CONNECT_WRONG_PASSWORD ||
          code == FREERDP_ERROR_AUTHENTICATION_FAILED)
        s->error = "Sign-in failed. Check the username and password in "
                   "Device options → Edit connection.";
      else if (mode == WINDOWS_SCREEN &&
               code == FREERDP_ERROR_CONNECT_HYBRID_REQUIRED_BY_SERVER)
        s->error = "This PC needs a username and password before connecting. "
                   "Add them in Device options → Edit connection.";
      else
        s->error = reason ? reason : "Remote Desktop connection failed.";
    }
  } else
    s->error = NULL;
  return s;
}
EXPORT const char *hs_error(Screen *s) {
  return s ? s->error : "Could not start Remote Desktop.";
}
EXPORT void hs_close(Screen *s) {
  if (!s)
    return;
  freerdp *f = s->base.instance;
  freerdp_disconnect(f);
  free(s->pointer);
  free(s->outgoing);
  free(s->incoming);
  free(s->delivered);
  DeleteCriticalSection(&s->lock);
  freerdp_context_free(f);
  freerdp_free(f);
}

EXPORT Screen *hs_open(const char *host, int port, const char *user,
                       const char *domain, const char *pass, const char *pin,
                       int mode) {
  // Entra domain logons can require the Windows credential provider even
  // when the PC advertises CredSSP. Keep the known path for saved TLS hosts.
  if (*pin && mode == NEGOTIATE && !strcasecmp(domain, "AzureAD"))
    mode = TLS_PASSWORD;
  Screen *s = attempt(host, port, user, domain, pass, pin, mode);
  if (!s || !*pin || !s->error || mode == WINDOWS_SCREEN)
    return s;

  // A negotiation refusal precedes the TLS handshake and any credentials.
  // Only then may we change the offer and still submit the password once.
  if (mode == TLS_PASSWORD && !s->actual[0] &&
      (s->failure == FREERDP_ERROR_CONNECT_HYBRID_REQUIRED_BY_SERVER ||
       s->failure == FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED)) {
    hs_close(s);
    s = attempt(host, port, user, domain, pass, pin, NEGOTIATE);
    if (!s || !s->error)
      return s;
  }
  // An authentication error can mean Windows needs an interactive logon.
  // Never resend rejected credentials or retry a certificate failure.
  if (!strcmp(s->actual, pin) &&
      (s->failure == FREERDP_ERROR_CONNECT_LOGON_FAILURE ||
       s->failure == FREERDP_ERROR_AUTHENTICATION_FAILED ||
       s->failure == FREERDP_ERROR_CONNECT_WRONG_PASSWORD ||
       s->failure == FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE ||
       s->failure == FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED)) {
    const char *original = s->error;
    hs_close(s);
    s = attempt(host, port, "", "", "", pin, WINDOWS_SCREEN);
    if (s && !s->actual[0] &&
        (s->failure == FREERDP_ERROR_CONNECT_HYBRID_REQUIRED_BY_SERVER ||
         s->failure == FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED))
      s->error = original;
  }
  return s;
}
EXPORT int hs_input(Screen *s, int kind, int a, int b, int c) {
  rdpInput *in = s->base.input;
  switch (kind) {
  case 0:
    return freerdp_input_send_mouse_event(in, a, b, c);
  case 1:
    return freerdp_input_send_keyboard_event_ex(in, b, FALSE, a);
  case 2:
    return freerdp_input_send_unicode_keyboard_event(
        in, b ? 0 : KBD_FLAGS_RELEASE, a);
  case 3:
    EnterCriticalSection(&s->lock);
    // The viewer disarms the subscription on blur or after a manual copy.
    s->request = a;
    if (!a) {
      free(s->incoming);
      s->incoming = NULL;
    }
    LeaveCriticalSection(&s->lock);
    return 1;
  default:
    return 0;
  }
}
EXPORT int hs_paste(Screen *s, const BYTE *data, int n) {
  if (!s->clip || n < 2 || n > TEXT_LIMIT)
    return 0;
  BYTE *buf = malloc(n);
  if (!buf)
    return 0;
  memcpy(buf, data, n);
  EnterCriticalSection(&s->lock);
  free(s->outgoing);
  s->outgoing = buf;
  s->sent = n;
  LeaveCriticalSection(&s->lock);
  CLIPRDR_FORMAT fmt = {.formatId = CF_UNICODETEXT};
  CLIPRDR_FORMAT_LIST list = {
      .common.msgType = CB_FORMAT_LIST, .numFormats = 1, .formats = &fmt};
  return s->clip->ClientFormatList(s->clip, &list) == 0;
}
// The returned pointer is borrowed until the next call. GDI always owns
// the full desktop. Send only the union of pending changes to the UI.
EXPORT int hs_poll(Screen *s, int wait, int paint, int *meta, BYTE **bytes) {
  rdpContext *c = &s->base;
  HANDLE h[64];
  if (freerdp_shall_disconnect_context(c))
    return -1;
  DWORD count = freerdp_get_event_handles(c, h, 64);
  if (!count)
    return -1;
  DWORD result = WaitForMultipleObjects(count, h, FALSE, wait);
  if (result == WAIT_FAILED ||
      (result != WAIT_TIMEOUT && !freerdp_check_event_handles(c)))
    return -1;
  if (s->cursor) {
    int k = s->cursor;
    s->cursor = 0;
    memcpy(meta, s->shape, sizeof(s->shape));
    *bytes = s->pointer;
    return k;
  }
  EnterCriticalSection(&s->lock);
  if (s->incoming) {
    free(s->delivered);
    *bytes = s->delivered = s->incoming;
    s->incoming = NULL;
    meta[0] = s->received;
    LeaveCriticalSection(&s->lock);
    return 5;
  }
  LeaveCriticalSection(&s->lock);
  if (!paint || !s->right)
    return 0;
  rdpGdi *g = c->gdi;
  if (!g || !g->primary_buffer || s->right > g->width ||
      s->bottom > g->height || g->stride < g->width * 4)
    return -1;
  meta[0] = g->width;
  meta[1] = g->height;
  meta[2] = s->left;
  meta[3] = s->top;
  meta[4] = s->right - s->left;
  meta[5] = s->bottom - s->top;
  meta[6] = g->stride;
  *bytes = g->primary_buffer;
  s->right = s->bottom = 0;
  return 1;
}
