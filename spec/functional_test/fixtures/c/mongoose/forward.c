#include "mongoose.h"

static long number(struct mg_http_message *hm, const char *key) {
  return mg_json_get_long(hm->body, key, 0);
}

static char *lookup(struct mg_str input, const char *path, const char *label) {
  return mg_json_get_str(input, path);
}

static void handle(struct mg_http_message *hm, struct mg_str defaults) {
  if (mg_match(hm->uri, mg_str("/values"), NULL)) {
    struct mg_str json = hm->body;
    long v = number(hm, "$.version");
    char *item = lookup(json, "$.item", "$.ignore");
    char *fallback = lookup(defaults, "$.fallback", "$.unused");
  }
}
