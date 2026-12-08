#pragma once
#include <webkit/webkit.h>

typedef void (*MaiWebXDCMessage)(const char *json, gpointer data);
typedef void (*MaiWebXDCFailure)(const char *message, gpointer data);

typedef struct {
  MaiWebXDCMessage message;
  MaiWebXDCFailure failure;
  gpointer data;
  GDestroyNotify destroy;
} MaiWebXDCCallbacks;

static inline void mai_webxdc_release(gpointer data) {
  MaiWebXDCCallbacks *callbacks = data;
  callbacks->destroy(callbacks->data);
  g_free(callbacks);
}

static inline void mai_webxdc_message(WebKitUserContentManager *manager, JSCValue *value,
    WebKitWebView *view) {
  MaiWebXDCCallbacks *callbacks = g_object_get_data(G_OBJECT(view), "pmai-webxdc-callbacks");
  char *json = jsc_value_to_json(value, 0);
  if (json) {
    callbacks->message(json, callbacks->data);
    g_free(json);
  }
}

static inline gboolean mai_webxdc_load_failed(WebKitWebView *view, WebKitLoadEvent event,
    const char *uri, GError *error, MaiWebXDCCallbacks *callbacks) {
  if (!g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED))
    callbacks->failure(error->message, callbacks->data);
  return TRUE;
}

static inline void mai_webxdc_process_stopped(WebKitWebView *view,
    WebKitWebProcessTerminationReason reason, MaiWebXDCCallbacks *callbacks) {
  callbacks->failure("The app's web process stopped. Close the app and reopen it.", callbacks->data);
}

static inline gboolean mai_webxdc_policy(WebKitWebView *view, WebKitPolicyDecision *decision,
    WebKitPolicyDecisionType type, gpointer data) {
  if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
    WebKitNavigationAction *action = webkit_navigation_policy_decision_get_navigation_action(
      WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    const char *uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
    if (uri && g_str_has_prefix(uri, "xdc://app/")) return FALSE;
  } else if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE &&
      webkit_response_policy_decision_is_mime_type_supported(WEBKIT_RESPONSE_POLICY_DECISION(decision))) {
    return FALSE;
  }
  webkit_policy_decision_ignore(decision);
  return TRUE;
}

static inline gboolean mai_webxdc_deny_permission(WebKitWebView *view,
    WebKitPermissionRequest *request, gpointer data) {
  webkit_permission_request_deny(request);
  return TRUE;
}

static inline GtkWidget *mai_webxdc_browser(const char *storage, const char *cache,
    const char *script, WebKitURISchemeRequestCallback resource, gpointer resource_data,
    GDestroyNotify resource_destroy, MaiWebXDCMessage message, MaiWebXDCFailure failure,
    gpointer data, GDestroyNotify destroy) {
  WebKitWebContext *context = webkit_web_context_new();
  WebKitSecurityManager *security = webkit_web_context_get_security_manager(context);
  webkit_security_manager_register_uri_scheme_as_secure(security, "xdc");
  webkit_security_manager_register_uri_scheme_as_cors_enabled(security, "xdc");
  webkit_web_context_register_uri_scheme(context, "xdc", resource, resource_data, resource_destroy);

  WebKitNetworkSession *session = webkit_network_session_new(storage, cache);
  WebKitSettings *settings = webkit_settings_new();
  webkit_settings_set_enable_webrtc(settings, FALSE);
  webkit_settings_set_enable_media_stream(settings, FALSE);
  webkit_settings_set_enable_hyperlink_auditing(settings, FALSE);
  webkit_settings_set_enable_dns_prefetching(settings, FALSE);
  webkit_settings_set_javascript_can_open_windows_automatically(settings, FALSE);

  const char *policy =
    "default-src 'none'; script-src xdc: 'unsafe-inline' 'unsafe-eval' blob:; "
    "style-src xdc: 'unsafe-inline'; img-src xdc: data: blob:; "
    "media-src xdc: data: blob:; font-src xdc: data:; connect-src xdc:; "
    "worker-src xdc: blob:; frame-src xdc:; form-action 'none'; base-uri 'none'";
  WebKitWebView *view = g_object_new(WEBKIT_TYPE_WEB_VIEW, "web-context", context,
    "network-session", session, "settings", settings, "default-content-security-policy", policy, NULL);
  g_object_unref(settings);
  g_object_unref(session);
  g_object_unref(context);

  WebKitUserContentManager *manager = webkit_web_view_get_user_content_manager(view);
  WebKitUserScript *bridge = webkit_user_script_new(script, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
    WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, NULL, NULL);
  webkit_user_content_manager_add_script(manager, bridge);
  webkit_user_script_unref(bridge);
  MaiWebXDCCallbacks *callbacks = g_new(MaiWebXDCCallbacks, 1);
  *callbacks = (MaiWebXDCCallbacks){ message, failure, data, destroy };
  g_object_set_data_full(G_OBJECT(view), "pmai-webxdc-callbacks", callbacks, mai_webxdc_release);
  g_signal_connect_object(manager, "script-message-received::webxdc",
    G_CALLBACK(mai_webxdc_message), view, 0);
  /* The manager belongs to this view. The script callback reads the view's data. */
  webkit_user_content_manager_register_script_message_handler(manager, "webxdc", NULL);
  g_signal_connect(view, "decide-policy", G_CALLBACK(mai_webxdc_policy), NULL);
  g_signal_connect(view, "permission-request", G_CALLBACK(mai_webxdc_deny_permission), NULL);
  g_signal_connect(view, "load-failed", G_CALLBACK(mai_webxdc_load_failed), callbacks);
  g_signal_connect(view, "web-process-terminated", G_CALLBACK(mai_webxdc_process_stopped), callbacks);
  return GTK_WIDGET(view);
}

static inline void mai_webxdc_load(GtkWidget *view) {
  webkit_web_view_load_uri(WEBKIT_WEB_VIEW(view), "xdc://app/index.html");
}

static inline void mai_webxdc_evaluate(GtkWidget *view, const char *script) {
  webkit_web_view_evaluate_javascript(WEBKIT_WEB_VIEW(view), script, -1, NULL, NULL, NULL, NULL, NULL);
}

static inline void mai_webxdc_finish(WebKitURISchemeRequest *request, const void *data, gsize length,
    const char *mime) {
  GBytes *bytes = g_bytes_new(data, length);
  GInputStream *stream = g_memory_input_stream_new_from_bytes(bytes);
  webkit_uri_scheme_request_finish(request, stream, length, mime);
  g_object_unref(stream);
  g_bytes_unref(bytes);
}

static inline void mai_webxdc_missing(WebKitURISchemeRequest *request) {
  GError *error = g_error_new_literal(G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "App resource not found.");
  webkit_uri_scheme_request_finish_error(request, error);
  g_error_free(error);
}
