#include "svgplayer.h"

#include <QCryptographicHash>
#include <QElapsedTimer>
#include <QSemaphore>
#include <QThreadPool>
#include <algorithm>
#include <limits>
#include <memory>

namespace {

constexpr int framesAhead = 4, mostFrames = 10000;
constexpr qint64 mostDrawn = 64 << 20;
constexpr qint64 rawUnit = 1 << 20;
constexpr int rawUnits = 64;
QSemaphore rawMemory(rawUnits);

int rawTokens(QSize size) {
    if (size.width() <= 0 || size.height() <= 0)
        return rawUnits + 1;
    const qint64 pixels = qint64(size.width()) * size.height();
    if (pixels > qint64(rawUnits) * rawUnit / 4)
        return rawUnits + 1;
    const qint64 bytes = pixels * 4;
    return std::max(1, int((bytes + rawUnit - 1) / rawUnit));
}

void deleteBytes(void *bytes) { delete static_cast<QByteArray *>(bytes); }

QImage unpacked(const QByteArray &packed, QSize size) {
    auto bits = std::make_unique<QByteArray>(qUncompress(packed));
    if (bits->size() != qint64(size.width()) * size.height() * 4)
        return {};
    QImage image(reinterpret_cast<uchar *>(bits->data()), size.width(), size.height(), QImage::Format_ARGB32_Premultiplied, deleteBytes, bits.get());
    if (!image.isNull())
        bits.release();
    return image;
}

}

QFuture<QByteArray> SvgPlayer::drawn(int index, bool required) {
    QFuture<QByteArray> &frame = m_frames[m_motion.inLoop(index)];
    if (frame.isValid())
        return frame;
    const QByteArray drawing = m_motion.drawing(m_motion.seconds(index));
    const QByteArray name = QCryptographicHash::hash(drawing, QCryptographicHash::Sha1);
    QFuture<QByteArray> &found = m_drawn[name];
    if (!found.isValid()) {
        const int tokens = rawTokens(m_size);
        if (required)
            rawMemory.acquire(tokens);
        else if (!rawMemory.tryAcquire(tokens))
            return {};
        found = QtFuture::makeReadyVoidFuture().then(QThreadPool::globalInstance(), [drawing, size = m_size, tokens] {
            QByteArray packed;
            {
                const QImage image = SvgMotion::draw(drawing, size);
                if (!image.isNull())
                    packed = qCompress(image.constBits(), image.sizeInBytes(), 1);
            }
            packed.squeeze();
            rawMemory.release(tokens);
            return packed;
        });
    }
    return frame = found;
}

PictureFrame SvgPlayer::read(QSize size, int index) {
    if (rawTokens(size) > rawUnits)
        return {};
    const std::optional<int> last = m_motion.last();
    const bool over = last && index > *last;
    if (over)
        index = *last;
    if (size != m_size || m_bytes > mostDrawn || m_frames.size() > mostFrames) {
        m_frames.clear();
        m_drawn.clear();
        m_shown.clear();
        m_bytes = 0;
        m_size = size;
    }
    QElapsedTimer clock;
    clock.start();
    const QFuture<QByteArray> found = drawn(index, true);
    for (int next = index + 1; next <= index + framesAhead && (!last || next <= *last); ++next)
        if (!drawn(next, false).isValid())
            break;
    const QByteArray packed = found.result();
    PictureFrame frame;
    frame.same = !m_last.isNull() && packed.constData() == m_shown.constData();
    if (!frame.same) {
        QImage image = unpacked(packed, size);
        if (image.isNull())
            return {};
        m_last = image;
        m_shown = packed;
        m_bytes = 0;
        for (const QFuture<QByteArray> &each : std::as_const(m_drawn))
            m_bytes += each.isFinished() ? each.result().size() : 0;
    }
    frame.image = m_last;
    if (last == 0)
        return frame;
    const auto ms = [](int frames) { return int(frames * qint64(1000) / SvgMotion::framesPerSecond); };
    const int left = last ? *last - index : std::numeric_limits<int>::max();
    const int frames = std::clamp(int(clock.elapsed()) * SvgMotion::framesPerSecond / 1000, 1, std::max(1, left));
    frame.plays = last ? 1 : 0;
    const int second = index % SvgMotion::framesPerSecond;
    frame.delay = ms(second + frames) - ms(second);
    frame.index = over ? 0 : index + frames - 1;
    return frame;
}
