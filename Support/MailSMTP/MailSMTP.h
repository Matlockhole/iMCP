#ifndef IMCP_MAIL_SMTP_H
#define IMCP_MAIL_SMTP_H
#include <curl/curl.h>
#include <string.h>

// Swift cannot call curl_easy_setopt's variadic ABI directly.
// Keep the password and MIME bytes off disk and out of process arguments.
struct MailBytes {
    const unsigned char *data;
    size_t count;
};

static inline size_t mailRead(char *buffer, size_t size, size_t count, void *context) {
    struct MailBytes *input = (struct MailBytes *)context;
    size_t length = size * count;
    if (length > input->count) length = input->count;
    if (length) memcpy(buffer, input->data, length);
    input->data += length;
    input->count -= length;
    return length;
}

static inline int mailSubmit(const char *url, const char *username, const char *password,
                             const char *from, const char *to,
                             const unsigned char *bytes, size_t length) {
    CURL *session = curl_easy_init();
    if (!session) return 0;
    struct MailBytes input = {bytes, length};
    struct curl_slist *recipients = curl_slist_append(NULL, to);
    int accepted = 0;
    long status = 0;
    if (!recipients) goto done;
#define MAIL_OPTION(key, value) if (curl_easy_setopt(session, key, value) != CURLE_OK) goto done
    MAIL_OPTION(CURLOPT_URL, url);
    MAIL_OPTION(CURLOPT_PROXY, "");
    MAIL_OPTION(CURLOPT_NOSIGNAL, 1L);
    MAIL_OPTION(CURLOPT_CONNECTTIMEOUT, 12L);
    MAIL_OPTION(CURLOPT_TIMEOUT, 45L);
    MAIL_OPTION(CURLOPT_USE_SSL, (long)CURLUSESSL_ALL);
    MAIL_OPTION(CURLOPT_SSLVERSION, (long)CURL_SSLVERSION_TLSv1_2);
    MAIL_OPTION(CURLOPT_SSL_VERIFYPEER, 1L);
    MAIL_OPTION(CURLOPT_SSL_VERIFYHOST, 2L);
    MAIL_OPTION(CURLOPT_USERNAME, username);
    MAIL_OPTION(CURLOPT_PASSWORD, password);
    MAIL_OPTION(CURLOPT_MAIL_FROM, from);
    MAIL_OPTION(CURLOPT_MAIL_RCPT, recipients);
    MAIL_OPTION(CURLOPT_READFUNCTION, mailRead);
    MAIL_OPTION(CURLOPT_READDATA, &input);
    MAIL_OPTION(CURLOPT_UPLOAD, 1L);
#undef MAIL_OPTION
    if (curl_easy_perform(session) == CURLE_OK && input.count == 0 &&
        curl_easy_getinfo(session, CURLINFO_RESPONSE_CODE, &status) == CURLE_OK) {
        accepted = status >= 200 && status < 300;
    }
done:
    curl_easy_cleanup(session);
    curl_slist_free_all(recipients);
    return accepted;
}
#endif
