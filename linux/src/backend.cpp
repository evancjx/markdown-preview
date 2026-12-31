#include "backend.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QSaveFile>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {

constexpr qint64 mostBytes = 64 * 1024 * 1024;
constexpr qint64 blockBytes = 64 * 1024;

enum class ReadResult { Done, TooLarge, Failed };

QString systemError(int number) { return QString::fromLocal8Bit(std::strerror(number)); }

ReadResult readText(const QString &path, QByteArray &text, bool &exact, QString &error) {
    const QByteArray name = QFile::encodeName(path);
    int descriptor;
    do {
        descriptor = ::open(name.constData(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    } while (descriptor < 0 && errno == EINTR);
    if (descriptor < 0) {
        error = systemError(errno);
        return ReadResult::Failed;
    }

    struct stat status;
    int inspected;
    do {
        inspected = ::fstat(descriptor, &status);
    } while (inspected < 0 && errno == EINTR);
    if (inspected < 0 || !S_ISREG(status.st_mode)) {
        error = systemError(inspected < 0 ? errno : EINVAL);
        ::close(descriptor);
        return ReadResult::Failed;
    }
    if (status.st_size > mostBytes) {
        error = systemError(EFBIG);
        ::close(descriptor);
        return ReadResult::TooLarge;
    }

    QFile file;
    if (!file.open(descriptor, QIODevice::ReadOnly, QFileDevice::AutoCloseHandle)) {
        error = file.errorString();
        ::close(descriptor);
        return ReadResult::Failed;
    }

    QByteArray bytes;
    while (bytes.size() <= mostBytes) {
        const QByteArray block = file.read(qMin(blockBytes, mostBytes + 1 - bytes.size()));
        if (block.isEmpty()) {
            if (file.error() != QFileDevice::NoError) {
                error = file.errorString();
                return ReadResult::Failed;
            }
            break;
        }
        bytes += block;
    }
    if (bytes.size() > mostBytes) {
        error = systemError(EFBIG);
        return ReadResult::TooLarge;
    }
    exact = bytes.isValidUtf8();
    text = exact ? bytes : QString::fromUtf8(bytes).toUtf8();
    return ReadResult::Done;
}

}

Backend::Backend(QObject *parent) : QObject(parent) {
    m_settle.setSingleShot(true);
    m_settle.setInterval(60);
    connect(&m_watcher, &QFileSystemWatcher::fileChanged, &m_settle, qOverload<>(&QTimer::start));
    connect(&m_watcher, &QFileSystemWatcher::directoryChanged, &m_settle, qOverload<>(&QTimer::start));
    connect(&m_settle, &QTimer::timeout, this, &Backend::check);
}

QString Backend::name() const { return QFileInfo(m_path).fileName(); }

void Backend::open(const QString &path, const QString &fragment) {
    if (!m_unsaved) {
        show(path, fragment);
        return;
    }
    if (QFileInfo(path).absoluteFilePath() == m_path) {
        emit placeRequested(fragment);
        return;
    }
    m_nextPath = path;
    m_nextFragment = fragment;
    setState(true, m_changedOnDisk, true);
    emit leaveRequested();
}

bool Backend::show(const QString &path, const QString &fragment) {
    const QFileInfo info(path);
    QByteArray text;
    bool editable = false;
    QString error;
    const ReadResult result = readText(info.absoluteFilePath(), text, editable, error);
    if (result == ReadResult::Failed) {
        setError(tr("Could not open %1").arg(info.fileName()));
        return false;
    }
    if (result == ReadResult::TooLarge) {
        setError(tr("%1 is too large to show").arg(info.fileName()));
        return false;
    }
    m_text = text;
    m_editable = editable;
    m_path = info.absoluteFilePath();
    setError({});
    setState(false, false, false);
    watch();
    emit pathChanged();
    emit opened(m_text, info.absolutePath(), fragment);
    return true;
}

void Backend::setState(bool unsaved, bool changedOnDisk, bool leaving) {
    if (unsaved == m_unsaved && changedOnDisk == m_changedOnDisk && leaving == m_leaving)
        return;
    m_unsaved = unsaved;
    m_changedOnDisk = changedOnDisk;
    m_leaving = leaving;
    emit stateChanged();
}

QByteArray Backend::asSaved(const QByteArray &text) const {
    if (!m_text.contains('\r'))
        return text;
    const qsizetype breaks = m_text.count('\n');
    if (breaks == 0 || m_text.count("\r\n") != breaks || text.count("\r\n") == text.count('\n'))
        return text;
    QByteArray lines = text;
    return lines.replace("\r\n", "\n").replace('\n', "\r\n");
}

void Backend::typed() { setState(true, m_changedOnDisk, m_leaving); }

void Backend::compare(const QByteArray &text) {
    if (m_unsaved && !m_changedOnDisk && asSaved(text) == m_text)
        setState(false, false, m_leaving);
}

bool Backend::save(const QByteArray &text, bool replace) {
    if (m_path.isEmpty() || !m_editable)
        return false;
    const QByteArray bytes = asSaved(text);
    QSaveFile file(m_path);
    file.setDirectWriteFallback(false);
    const bool written = file.open(QIODevice::WriteOnly) && file.write(bytes) == bytes.size() && file.flush();
    if (QFile now(m_path); !replace && now.exists()) {
        QByteArray there;
        bool exact = false;
        QString error;
        if (readText(m_path, there, exact, error) != ReadResult::Done) {
            setError(tr("Could not save %1: %2").arg(name(), error));
            return false;
        }
        if (there != m_text && there != bytes) {
            setState(m_unsaved, true, m_leaving);
            emit conflicted();
            return false;
        }
    }
    if (!written || !file.commit()) {
        setError(tr("Could not save %1: %2").arg(name(), file.errorString()));
        return false;
    }
    m_text = bytes;
    setError({});
    setState(false, false, m_leaving);
    watch();
    return true;
}

void Backend::takeFromDisk() {
    QByteArray text;
    bool editable = false;
    QString error;
    if (readText(m_path, text, editable, error) != ReadResult::Done) {
        setError(tr("Could not open %1").arg(name()));
        return;
    }
    m_text = text;
    m_editable = editable;
    setState(false, false, false);
    emit pathChanged();
    emit changed(m_text);
}

bool Backend::mayClose() {
    if (!m_unsaved)
        return true;
    m_nextPath.clear();
    setState(true, m_changedOnDisk, true);
    emit leaveRequested();
    return false;
}

void Backend::saveAndLeave(const QByteArray &text, bool replace) {
    if (save(text, replace))
        discardAndLeave();
}

void Backend::stay() {
    setState(m_unsaved, m_changedOnDisk, false);
    emit stayed();
}

void Backend::discardAndLeave() {
    if (m_nextPath.isEmpty()) {
        setState(m_unsaved, m_changedOnDisk, false);
        emit closeRequested();
    } else if (!show(m_nextPath, m_nextFragment)) {
        stay();
    }
}

void Backend::refuseEdit() { setError(tr("%1 is not UTF-8 text, so it cannot be edited here").arg(name())); }

void Backend::setError(const QString &error) {
    if (error == m_error)
        return;
    m_error = error;
    emit errorChanged();
}

void Backend::watch() {
    const QStringList before = m_watcher.files() + m_watcher.directories();
    QStringList wanted{m_path, QFileInfo(m_path).absolutePath()};
    QFileInfo link(m_path);
    for (int i = 0; i < 8 && link.isSymLink(); ++i) {
        link.setFile(link.symLinkTarget());
        wanted << link.absolutePath();
    }
    for (const QString &path : before)
        if (!wanted.contains(path))
            m_watcher.removePath(path);
    for (const QString &path : wanted)
        if (!before.contains(path) && QFileInfo::exists(path))
            m_watcher.addPath(path);
}

void Backend::check() {
    if (m_path.isEmpty())
        return;
    watch();
    QByteArray text;
    bool exact = false;
    QString error;
    if (readText(m_path, text, exact, error) != ReadResult::Done)
        return;
    if (text == m_text) {
        setState(m_unsaved, false, m_leaving);
        if (!m_unsaved && exact != m_editable) {
            m_editable = exact;
            emit pathChanged();
        }
        return;
    }
    if (m_unsaved) {
        setState(true, true, m_leaving);
        return;
    }
    m_text = text;
    if (exact != m_editable) {
        m_editable = exact;
        emit pathChanged();
    }
    emit changed(m_text);
}
