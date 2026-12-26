import Foundation

public enum VideoLink {
    public enum Problem: LocalizedError, Equatable {
        case invalid, kinopoisk, youtube, playlist, page, unsupported, placeholder, http(Int)

        public var errorDescription: String? {
            switch self {
            case .invalid: return "Нужна ссылка HTTPS без логина и пароля."
            case .kinopoisk: return "Это страница Кинопоиска. Smooth не получает из плеера кадры для обработки. Если у вас есть видеофайл без защиты, выберите его в Файлах."
            case .youtube: return "Это страница YouTube. Для обработки своего ролика скачайте MP4 из YouTube Studio и выберите его в Файлах."
            case .playlist: return "Из плейлистов поддерживаются открытые M3U8 с готовой записью."
            case .page: return "На странице не найдена доступная ссылка на видео. Вставьте прямую ссылку на файл."
            case .unsupported: return "По ссылке нет поддерживаемого видеофайла."
            case .placeholder: return "Плеер отдал заглушку без видео. Запустите фильм и выберите другой источник."
            case .http(403): return "Сайт отказал в доступе (403). Ссылка могла устареть или требовать сеанс браузера. Выберите другой источник или импортируйте файл."
            case .http(let code): return "Сервер ответил кодом \(code). Проверьте доступ и срок действия ссылки."
            }
        }
    }

    public static func parse(_ text: String, relativeTo base: URL? = nil) throws -> URL {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, let url = URL(string: input, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { throw Problem.invalid }
        let domain = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        func matches(_ name: String) -> Bool { domain == name || domain.hasSuffix("." + name) }
        if matches("cdn-vk.ru") && url.path.lowercased() == "/res/i/video/stub.mp4" { throw Problem.placeholder }
        if matches("kinopoisk.ru") || matches("kinopoisk.com") { throw Problem.kinopoisk }
        if matches("youtube.com") || matches("youtu.be") || matches("youtube-nocookie.com") { throw Problem.youtube }
        if ["m3u", "mpd"].contains(url.pathExtension.lowercased()) { throw Problem.playlist }
        return url
    }

    public static func fileExtension(mime: String, name: String) throws -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if mime.contains("mpegurl") || mime.contains("dash+xml") { throw Problem.playlist }
        let formats = ["mp4","m4v","mov","mkv","avi","webm","wmv","ts","flv","vob","mpg","mpeg","3gp","m2ts"]
        if mime.hasPrefix("video/") || ["", "application/octet-stream", "application/mp4", "application/x-matroska"].contains(mime) {
            if formats.contains(ext) { return ext }
            if let type = ["video/mp4":"mp4", "application/mp4":"mp4", "video/quicktime":"mov",
                           "video/webm":"webm", "video/x-matroska":"mkv", "video/x-msvideo":"avi",
                           "video/mp2t":"ts", "application/x-matroska":"mkv"][mime] { return type }
        }
        throw Problem.unsupported
    }
}
