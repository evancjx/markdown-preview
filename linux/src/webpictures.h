#pragma once

#include <QCache>
#include <QFutureWatcher>
#include <QHash>
#include <QHostAddress>
#include <QObject>
#include <QQueue>
#include <QUrl>
#include <functional>

class QNetworkReply;

class WebPictures : public QObject {
    Q_OBJECT

public:
    using Use = std::function<void(const QByteArray &bytes)>;

    explicit WebPictures(QObject *parent = nullptr);
    ~WebPictures() override { stop(); }

    static QUrl url(const QByteArray &address);
    static bool publicAddress(const QHostAddress &address);
    void get(const QByteArray &address, bool whole, Use use);
    void stop();

    static constexpr qsizetype largest = 64 << 20;
    static constexpr int most = 6;
    static inline bool allowsPlainHttp = false;
    static inline bool allowsPrivateAddresses = false;

private:
    struct Load {
        bool whole = false;
        QList<Use> uses;
        QNetworkReply *reply = nullptr;
        QList<QHostAddress> addresses;
        QUrl url;
        qsizetype nextAddress = 0;
        int redirects = 0;
        quint64 token = 0;
    };
    void sendNext();
    void resolve(const QByteArray &address, const QUrl &url, int redirects);
    void resolved(const QByteArray &address, quint64 token, const QUrl &url, const QList<QHostAddress> &addresses);
    void send(const QByteArray &address);
    void arrived(const QByteArray &address);
    void end(const QByteArray &address, const QByteArray &bytes, bool whole);
    void drop(QNetworkReply *reply);

    QHash<QByteArray, Load> m_loads;
    QQueue<QByteArray> m_waiting;
    QFutureWatcher<void> m_ready;
    QCache<QByteArray, QByteArray> m_kept;
    quint64 m_token = 0;
};
