#include "webpictures.h"

#include "picturereader.h"

#include <QCoreApplication>
#include <QHostInfo>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkProxy>
#include <QFuture>
#include <QSslConfiguration>
#include <QThreadPool>
#include <QTimer>
#include <QVariant>

namespace {

constexpr qsizetype keptBytes = 64 << 20, startBytes = 64 << 10;
constexpr int mostRedirects = 5;
constexpr std::chrono::seconds silence{30};
constexpr std::chrono::minutes longest{5};

QNetworkAccessManager &network() {
    static auto *const shared = [] {
        auto *manager = new QNetworkAccessManager(qApp);
        manager->setProxy(QNetworkProxy::NoProxy);
        return manager;
    }();
    return *shared;
}

bool inSubnet(const QHostAddress &address, const char *network, int prefix) {
    return address.isInSubnet(QHostAddress(QString::fromLatin1(network)), prefix);
}

bool publicIpv4(quint32 address) {
    static const QList<QPair<QHostAddress, int>> blocked = {
        {QHostAddress("0.0.0.0"), 8},
        {QHostAddress("10.0.0.0"), 8},
        {QHostAddress("100.64.0.0"), 10},
        {QHostAddress("127.0.0.0"), 8},
        {QHostAddress("169.254.0.0"), 16},
        {QHostAddress("172.16.0.0"), 12},
        {QHostAddress("192.0.2.0"), 24},
        {QHostAddress("192.88.99.0"), 24},
        {QHostAddress("192.168.0.0"), 16},
        {QHostAddress("198.18.0.0"), 15},
        {QHostAddress("198.51.100.0"), 24},
        {QHostAddress("203.0.113.0"), 24},
        {QHostAddress("224.0.0.0"), 4},
        {QHostAddress("240.0.0.0"), 4},
    };
    const QHostAddress found(address);
    if (found.isInSubnet(QHostAddress("192.0.0.0"), 24) && address != 0xc0000009 && address != 0xc000000a)
        return false;
    for (const auto &[network, prefix] : blocked)
        if (found.isInSubnet(network, prefix))
            return false;
    return true;
}

QByteArray hostHeader(const QUrl &url) {
    const QString name = url.host();
    QByteArray host = name.contains(':') ? name.toUtf8() : QUrl::toAce(name);
    if (name.contains(':')) {
        host.prepend('[');
        host.append(']');
    }
    if (url.port() != -1) {
        host.append(':');
        host.append(QByteArray::number(url.port()));
    }
    return host;
}

QFuture<void> certificates() {
    static const QFuture<void> read =
        QtFuture::makeReadyVoidFuture().then(QThreadPool::globalInstance(), [] { QSslConfiguration::defaultConfiguration(); });
    return read;
}

}

WebPictures::WebPictures(QObject *parent) : QObject(parent), m_kept(keptBytes) {
    connect(&m_ready, &QFutureWatcher<void>::finished, this, &WebPictures::sendNext);
}

QUrl WebPictures::url(const QByteArray &address) {
    const QByteArray trimmed = address.trimmed();
    if (trimmed.left(4).toLower() != "http")
        return {};
    QUrl url(QString::fromUtf8(trimmed));
    if (url.host().isEmpty() || (url.scheme() != "https" && url.scheme() != "http"))
        return {};
    if (url.scheme() == "http" && !allowsPlainHttp) {
        url.setScheme("https");
        if (url.port() == 80)
            url.setPort(-1);
    }
    return url;
}

bool WebPictures::publicAddress(const QHostAddress &address) {
    bool isIpv4 = false;
    const quint32 ipv4 = address.toIPv4Address(&isIpv4);
    if (isIpv4)
        return publicIpv4(ipv4);
    if (inSubnet(address, "64:ff9b::", 96)) {
        const Q_IPV6ADDR ipv6 = address.toIPv6Address();
        const quint32 translated = quint32(ipv6[12]) << 24 | quint32(ipv6[13]) << 16 | quint32(ipv6[14]) << 8 | ipv6[15];
        return publicIpv4(translated);
    }
    if (!inSubnet(address, "2000::", 3))
        return false;
    if (inSubnet(address, "2001::", 23)) {
        if (address == QHostAddress("2001:1::1") || address == QHostAddress("2001:1::2") || address == QHostAddress("2001:1::3"))
            return true;
        return inSubnet(address, "2001:3::", 32) || inSubnet(address, "2001:4:112::", 48);
    }
    return !inSubnet(address, "2001:db8::", 32) && !inSubnet(address, "2002::", 16) && !inSubnet(address, "3fff::", 20);
}

void WebPictures::get(const QByteArray &address, bool whole, Use use) {
    if (const QByteArray *kept = m_kept.object(address)) {
        use(QByteArray(*kept));
        return;
    }
    Load &load = m_loads[address];
    load.whole |= whole;
    load.uses.append(std::move(use));
    if (load.uses.size() == 1) {
        load.token = ++m_token;
        m_waiting.enqueue(address);
        sendNext();
    } else if (load.whole && load.reply) {
        load.reply->setReadBufferSize(0);
    }
}

void WebPictures::stop() {
    m_waiting.clear();
    m_kept.clear();
    for (const Load &load : std::exchange(m_loads, {}))
        if (load.reply)
            drop(load.reply);
}

void WebPictures::drop(QNetworkReply *reply) {
    reply->disconnect(this);
    reply->abort();
    reply->deleteLater();
}

void WebPictures::sendNext() {
    if (const QFuture<void> read = certificates(); !read.isFinished()) {
        m_ready.setFuture(read);
        return;
    }
    while (!m_waiting.isEmpty() && m_loads.size() - m_waiting.size() < most) {
        const QByteArray address = m_waiting.dequeue();
        const QUrl wanted = url(address);
        if (wanted.isValid())
            resolve(address, wanted, 0);
        else
            end(address, {}, true);
    }
}

void WebPictures::resolve(const QByteArray &address, const QUrl &url, int redirects) {
    auto load = m_loads.find(address);
    if (load == m_loads.end())
        return;
    load->url = url;
    load->redirects = redirects;
    load->addresses.clear();
    load->nextAddress = 0;
    const quint64 token = load->token;
    QHostAddress literal;
    if (literal.setAddress(url.host())) {
        resolved(address, token, url, {literal});
        return;
    }
    QHostInfo::lookupHost(url.host(), this, [this, address, token, url](const QHostInfo &found) {
        resolved(address, token, url, found.addresses());
    });
}

void WebPictures::resolved(const QByteArray &address, quint64 token, const QUrl &url, const QList<QHostAddress> &addresses) {
    auto load = m_loads.find(address);
    if (load == m_loads.end() || load->token != token || load->url != url)
        return;
    for (const QHostAddress &found : addresses)
        if ((allowsPrivateAddresses || publicAddress(found)) && !load->addresses.contains(found))
            load->addresses.append(found);
    if (load->addresses.isEmpty()) {
        end(address, {}, true);
        return;
    }
    send(address);
}

void WebPictures::send(const QByteArray &address) {
    auto found = m_loads.find(address);
    if (found == m_loads.end() || found->nextAddress >= found->addresses.size())
        return;
    Load &load = found.value();
    QUrl connected = load.url;
    connected.setHost(load.addresses.at(load.nextAddress++).toString());
    QNetworkRequest request(connected);
    request.setRawHeader("Host", hostHeader(load.url));
    request.setHeader(QNetworkRequest::UserAgentHeader, "MarkdownPreview");
    request.setRawHeader("Accept-Language", "*");
    request.setAttribute(QNetworkRequest::CookieLoadControlAttribute, QNetworkRequest::Manual);
    request.setAttribute(QNetworkRequest::CookieSaveControlAttribute, QNetworkRequest::Manual);
    request.setAttribute(QNetworkRequest::AuthenticationReuseAttribute, QNetworkRequest::Manual);
    request.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::ManualRedirectPolicy);
    request.setMaximumRedirectsAllowed(mostRedirects);
    request.setTransferTimeout(silence);
    if (load.url.scheme() == "https") {
        request.setPeerVerifyName(load.url.host());
        request.setAttribute(QNetworkRequest::Http2AllowedAttribute, false);
    }
    QNetworkReply *reply = network().get(request);
    load.reply = reply;
    reply->setReadBufferSize(load.whole ? 0 : 2 * startBytes);
    connect(reply, &QNetworkReply::readyRead, this, [this, address] { arrived(address); });
    connect(reply, &QNetworkReply::finished, this, [this, reply, address] {
        auto found = m_loads.find(address);
        if (found == m_loads.end() || found->reply != reply)
            return;
        Load &load = found.value();
        const QVariant redirect = reply->attribute(QNetworkRequest::RedirectionTargetAttribute);
        if (redirect.isValid()) {
            const QUrl redirection = redirect.toUrl();
            const QUrl target = load.url.resolved(redirection);
            const QUrl checked = WebPictures::url(target.toEncoded());
            if (!redirection.isValid() || load.redirects >= mostRedirects || (load.url.scheme() == "https" && target.scheme() != "https") || !checked.isValid()) {
                end(address, {}, true);
                return;
            }
            const int redirects = load.redirects + 1;
            drop(reply);
            load.reply = nullptr;
            resolve(address, checked, redirects);
            return;
        }
        if (reply->error() != QNetworkReply::NoError && load.nextAddress < load.addresses.size()) {
            drop(reply);
            load.reply = nullptr;
            send(address);
            return;
        }
        const bool loaded = reply->error() == QNetworkReply::NoError && reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() == 200;
        end(address, loaded && reply->bytesAvailable() <= largest ? reply->readAll() : QByteArray(), true);
    });
    QTimer::singleShot(longest, reply, &QNetworkReply::abort);
}

void WebPictures::arrived(const QByteArray &address) {
    auto found = m_loads.find(address);
    if (found == m_loads.end() || !found->reply)
        return;
    Load &load = found.value();
    const qint64 here = load.reply->bytesAvailable();
    if (here > largest || load.reply->header(QNetworkRequest::ContentLengthHeader).toLongLong() > largest) {
        end(address, {}, true);
        return;
    }
    if (load.whole || here < startBytes)
        return;
    if (load.reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() != 200) {
        end(address, {}, true);
        return;
    }
    const QByteArray start = load.reply->peek(startBytes);
    if (PictureReader({}, start).size().isValid()) {
        end(address, start, false);
        return;
    }
    load.whole = true;
    load.reply->setReadBufferSize(0);
}

void WebPictures::end(const QByteArray &address, const QByteArray &bytes, bool whole) {
    auto found = m_loads.find(address);
    if (found == m_loads.end())
        return;
    const Load load = found.value();
    m_loads.erase(found);
    if (load.reply)
        drop(load.reply);
    if (whole && !bytes.isEmpty())
        m_kept.insert(address, new QByteArray(bytes), bytes.size());
    QTimer::singleShot(0, this, &WebPictures::sendNext);
    for (const Use &use : load.uses)
        use(bytes);
}
