#include "video_page.h"
#include <libxml/HTMLparser.h>
#include <libxml/xpath.h>
#include <string.h>

char *smooth_video_source(const char *html, int length) {
    htmlDocPtr doc = htmlReadMemory(html, length, NULL, "UTF-8",
        HTML_PARSE_NONET | HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING);
    if (!doc) return NULL;
    xmlXPathContextPtr ctx = xmlXPathNewContext(doc);
    xmlXPathObjectPtr result = ctx ? xmlXPathEvalExpression(
        BAD_CAST "(//video/@src | //video/source/@src | //meta[@property='og:video:url' or @property='og:video' or @property='og:video:secure_url']/@content)[normalize-space(.) != ''][1]", ctx) : NULL;
    char *source = NULL;
    if (result && !xmlXPathNodeSetIsEmpty(result->nodesetval)) {
        xmlChar *value = xmlNodeGetContent(result->nodesetval->nodeTab[0]);
        if (value) source = strdup((const char *)value);
        xmlFree(value);
    }
    if (result) xmlXPathFreeObject(result);
    if (ctx) xmlXPathFreeContext(ctx);
    xmlFreeDoc(doc);
    return source;
}
