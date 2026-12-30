// Copyright 2026 Mansour Damanpak
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation

/// TelegramMessenger/TinyASR model card and LFS metadata, checked 2026-12-30.
/// The expanded pins and exact native language lists are from the same files
/// (docs/design/transcription/telegram.md, T2–T3).
public enum TinyASRCatalog {
    public static let revision = "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"

    public struct Pack: Identifiable, Equatable, Sendable {
        public let id: String
        public let languages: [String]
        let model: Artifact
        let vad: Artifact

        /// Estimate from sizes only. A retry can reuse both compressed
        /// partials and a detector installed by a different pack.
        public var downloadBytes: Int64 { model.remainingBytes + vad.remainingBytes }

        var receiptURL: URL { directory.appendingPathComponent(id + ".verified.json") }
        var receipt: Receipt { Receipt(id: id, revision: revision, languages: languages, model: model, vad: vad) }
    }

    private static let detector = Artifact(
        filename: "silero_vad.onnx",
        compressed: Pin(bytes: 1_936_861, sha256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"),
        expanded: Pin(bytes: 2_204_103, sha256: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")
    )

    private static func pack(_ id: String, _ languages: [String], compressed: Pin, expanded: Pin) -> Pack {
        Pack(
            id: id, languages: languages,
            model: Artifact(filename: "\(id).tzf", compressed: compressed, expanded: expanded),
            vad: detector
        )
    }

    public static let packs: [Pack] = [
        pack(
            "en-ru-uk", ["en", "ru", "uk"],
            compressed: Pin(bytes: 33_400_935, sha256: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53"),
            expanded: Pin(bytes: 38_257_705, sha256: "78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69")
        ),
        pack(
            "fa", ["fa"],
            compressed: Pin(bytes: 35_815_690, sha256: "88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f"),
            expanded: Pin(bytes: 40_114_515, sha256: "a80a02ad9ebf8d07b44ab748f7117a76406dab060b4db24d919095e4aab18d8e")
        ),
        pack(
            "am", ["am"],
            compressed: Pin(bytes: 36_730_123, sha256: "51a75b6df8bdc1b1d220015c5a9849499dfe63b8e1c59b7e9d4fa5777f6bb827"),
            expanded: Pin(bytes: 41_182_851, sha256: "a055c0c0e7b50a5ee20f1a7185f8da096138e3f6f863abac93cb2eae8f4b59e6")
        ),
        pack(
            "ar", ["ar", "ar-EG", "ar-Levantine", "ar-Gulf", "ar-IQ", "ar-MA", "ar-DZ", "ar-TN", "ar-LY", "ar-SD", "ar-YE", "ar-MR"],
            compressed: Pin(bytes: 31_288_180, sha256: "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3"),
            expanded: Pin(bytes: 47_732_701, sha256: "9d7104277ee5cb5e6e2b66ad135ea1eea841ea43b1eb4108227e1ad47bcfaf41")
        ),
        pack(
            "be", ["be"],
            compressed: Pin(bytes: 36_771_925, sha256: "550c75a2e67f7d9a8f9a294a30d174ea3d4e6823035ce7905581f034c406f744"),
            expanded: Pin(bytes: 41_182_431, sha256: "9a7deed4e0a6d5e9a6c700b4f50a450fccd0866c13aebea8cd6600aca3491e40")
        ),
        pack(
            "bg-sr-hr-bs-sl-mk", ["bg", "sr", "sr_latn", "hr", "bs", "sl", "mk"],
            compressed: Pin(bytes: 36_792_910, sha256: "5a0818f88129b4ca15a6e5684901329a056661d9b8b8025d69ac8bb242d9d189"),
            expanded: Pin(bytes: 41_178_617, sha256: "e368b3d48c6cf6d33f7b601eda3eed32c29240ac84ee03950daedcc41e4f9eb3")
        ),
        pack(
            "bn", ["bn"],
            compressed: Pin(bytes: 35_834_382, sha256: "acf676cdf33b97072f83224a5af7af105f1a4d86d7e448b6a4afc5d387cba791"),
            expanded: Pin(bytes: 40_115_488, sha256: "4ffebaba81f6b29ea4a17e36c7027469b582ef53bd813c640176db3418bb8d04")
        ),
        pack(
            "el", ["el"],
            compressed: Pin(bytes: 35_845_004, sha256: "d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361"),
            expanded: Pin(bytes: 40_113_843, sha256: "1812d4438bf59356ffc03658f2a6889b59a7dec00269f3735a0c7465e55c5c6a")
        ),
        pack(
            "en-es-it-pt", ["en", "es", "it", "pt"],
            compressed: Pin(bytes: 32_201_841, sha256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"),
            expanded: Pin(bytes: 36_923_569, sha256: "93d31b5893148bc52012611ad0075fd84d1b51eee5b32bac8fca39fa1c8afdf3")
        ),
        pack(
            "en-fa", ["en", "fa"],
            compressed: Pin(bytes: 30_111_631, sha256: "026ec5da9f9eede7619f2c18e1fe2766a389dd6368f998572d2edc7cb9e36411"),
            expanded: Pin(bytes: 34_619_127, sha256: "35464d05b0f542c898a1194fb7d5abcb99f2743760abcf4dc48934e08a0583c8")
        ),
        pack(
            "en-km", ["en", "km"],
            compressed: Pin(bytes: 30_127_841, sha256: "3c967ecf85208ef859f8610084df306b844f01a82f072aeda1413f960774d590"),
            expanded: Pin(bytes: 34_618_350, sha256: "5ab914b9d8e694ebfbb97483e732b0988ba2921baf4d36ce65f75182ca8d92d1")
        ),
        pack(
            "fr-de", ["fr", "de"],
            compressed: Pin(bytes: 32_274_593, sha256: "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226"),
            expanded: Pin(bytes: 37_013_290, sha256: "18d414e8063fc51930fde88790432d1072043f8a23962c494371471d3cdbb4dc")
        ),
        pack(
            "gu-bn-pa-si-or-as", ["gu", "bn", "pa", "si", "or", "as"],
            compressed: Pin(bytes: 38_290_793, sha256: "5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d"),
            expanded: Pin(bytes: 42_788_832, sha256: "51e11a0bd0b8f4d5ca1f5fd30211fb9f5f06e9de6a19a7a14af079e7c96bbab1")
        ),
        pack(
            "he", ["he"],
            compressed: Pin(bytes: 37_799_563, sha256: "dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365"),
            expanded: Pin(bytes: 42_249_722, sha256: "5e31c234cc34fa53237b0064ddf077f2d82379948b7897390817b63c9e6e02bf")
        ),
        pack(
            "hi-mr-ur", ["hi", "hi-Deva", "mr", "mr-Deva", "ur"],
            compressed: Pin(bytes: 31_845_582, sha256: "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed"),
            expanded: Pin(bytes: 42_916_681, sha256: "8b936c34c4aa1857425c016e5e304db87419129d3509835fd539ade5ddd4a133")
        ),
        pack(
            "hu-fi-et", ["hu", "fi", "et"],
            compressed: Pin(bytes: 37_774_766, sha256: "1a9748a89206e1dd0d34111d36e9c26e6ce81118da9258287601adcaaebca353"),
            expanded: Pin(bytes: 42_240_304, sha256: "0195c174615b8ebf537631b4d7e701afccb4267fbca371d0db6b58ab89790566")
        ),
        pack(
            "id-ms", ["id", "ms"],
            compressed: Pin(bytes: 31_307_736, sha256: "5f4dc3a9a59b4ffbac3dfcef3cbd487c1859cb3967f38c1400e7a85230ae7eac"),
            expanded: Pin(bytes: 37_020_915, sha256: "6cf71c6dff66da4e56b82cba4aa1b2042674cd3da3ba599e84e9fdf9b3533b3b")
        ),
        pack(
            "ja", ["ja", "ja-Hira", "ja-Kana"],
            compressed: Pin(bytes: 38_764_152, sha256: "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7"),
            expanded: Pin(bytes: 43_302_166, sha256: "a26b9d0a81371d26fd8bb53feff6488051496d9843da86a74f5838dc560b6da8")
        ),
        pack(
            "ka-hy", ["ka", "hy"],
            compressed: Pin(bytes: 36_813_389, sha256: "28977ea8f4dae34968e1bc8f717dc8c34773fdbad97e5991c4fa369e22e5d73b"),
            expanded: Pin(bytes: 41_183_471, sha256: "597b4283e5d0656afa6442e6e01d080370b4706e089fc518c429cc75a971d2df")
        ),
        pack(
            "kk-ky", ["kk", "ky"],
            compressed: Pin(bytes: 37_766_858, sha256: "9af0bc3bb49824d7c5e02a9f81118b19d5d8984af75479a8ab18e8e0ccc7bd12"),
            expanded: Pin(bytes: 42_249_763, sha256: "10a4794ec58ad81a25be9e41e15c06f7a0e8fb567091730cdf69309a50a094fd")
        ),
        pack(
            "ko", ["ko"],
            compressed: Pin(bytes: 37_771_646, sha256: "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0"),
            expanded: Pin(bytes: 42_241_406, sha256: "e35c44fd5da9f41daed7a7a2f18ef5cf3c00946a828de698258a28dce367dc4b")
        ),
        pack(
            "ku", ["ku-Kurmanji", "ku-Sorani"],
            compressed: Pin(bytes: 36_787_158, sha256: "142e1985f19571e75761fecd7d40d27d67f6c21090e4245cdebbb28205b08ae8"),
            expanded: Pin(bytes: 41_178_347, sha256: "0c0a05fb7876b20ebe3abbe58ccddf56f2294561bd75ee175e4a8939f26d20ca")
        ),
        pack(
            "lt-lv", ["lt", "lv"],
            compressed: Pin(bytes: 36_807_639, sha256: "908d833e27a77289c20ff114b9567e45836d33eb7b79af037df649906b7d6991"),
            expanded: Pin(bytes: 41_175_992, sha256: "6b9cd898258b9e7eef85879e0b41a2af56e91ca6975aa5a570ef3e5f3b388148")
        ),
        pack(
            "mn", ["mn"],
            compressed: Pin(bytes: 36_715_471, sha256: "4ad0c074a4996f2e7de27a96504b5967fb53dc218b1c701c7c7b34d87f50f295"),
            expanded: Pin(bytes: 41_184_009, sha256: "499b413f1e53cedb90c535c62ed024622130e67bfe0762fcf4b8a075b583d32d")
        ),
        pack(
            "my", ["my"],
            compressed: Pin(bytes: 35_838_550, sha256: "d0deec7b8c745e5f66424c3b98e745d300b0c5f881372a040216dfcbdffda7ce"),
            expanded: Pin(bytes: 40_117_529, sha256: "98a6517d220300f8fe9ff2a40b54097a0157149f2efbdf3bc453377b4c65ea09")
        ),
        pack(
            "nl-sv-no-da-is-af", ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"],
            compressed: Pin(bytes: 38_278_216, sha256: "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234"),
            expanded: Pin(bytes: 42_774_575, sha256: "e1e95c3cee91f2c3f812ef772588260b91312858924b791976af831baa1604be")
        ),
        pack(
            "pl-cs-sk", ["pl", "cs", "sk"],
            compressed: Pin(bytes: 31_813_763, sha256: "66ecf9a7b787e9dc77e8b1eb56357e38f309101ea8c531825b34961f8da891fd"),
            expanded: Pin(bytes: 39_697_123, sha256: "85fe86f3c4dd21c290d8e564def1b3c0b45c92590a39f17baf3205d16189ca84")
        ),
        pack(
            "ro-sq", ["ro", "sq"],
            compressed: Pin(bytes: 36_809_390, sha256: "3ded1e7a2330cf38ebabbf1521d90f91ab6f3c32fbf01be009910fc190546d91"),
            expanded: Pin(bytes: 41_175_750, sha256: "4e87e1938a0ec5c6e709c9e8188cb206e70c85abaa02097ce4ea2d7e6da335bf")
        ),
        pack(
            "ta-te-kn-ml", ["ta", "te", "kn", "ml"],
            compressed: Pin(bytes: 38_749_394, sha256: "650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853"),
            expanded: Pin(bytes: 43_324_246, sha256: "f00f25e36f8c93b2fa5dc013551082da6084efc23154eab9f60aaf35500659e4")
        ),
        pack(
            "tg", ["tg"],
            compressed: Pin(bytes: 36_742_394, sha256: "362f72d70df36b7c7dfeb78b440165d2c3035468dcb39eed0997aa371ebe2f69"),
            expanded: Pin(bytes: 41_182_427, sha256: "1b08f1e609a6d5f92e7f1e38ef9177318736edba49846278df07078a0ae0fd21")
        ),
        pack(
            "th-lo", ["th", "lo"],
            compressed: Pin(bytes: 36_804_870, sha256: "0293cfe94a3a344c308365e348570427d6436f7bcc737da961d69eedc4c2b7d8"),
            expanded: Pin(bytes: 41_183_271, sha256: "2d80ed75a6ac3e7e7bf7a584f8ec3c879e82f100e5d0a5559147623e1764a42e")
        ),
        pack(
            "tk", ["tk"],
            compressed: Pin(bytes: 36_778_359, sha256: "17c8a03f92f6a80f3d20536fea81b685b8fe801f7b2226c767cf0f27fb27c967"),
            expanded: Pin(bytes: 41_178_490, sha256: "949368e54cf9627e7efb169359b4efbc371a05f72db30a0065d5cb939d579fac")
        ),
        pack(
            "tr-az", ["tr", "az"],
            compressed: Pin(bytes: 31_313_496, sha256: "8c24de3262e4615cb0734a32be7ebf9e48eaddf60d9a9bfd4f95d16bb0691a78"),
            expanded: Pin(bytes: 37_020_527, sha256: "7026d94521e77c9a85daa14a24a5b255cb27fce9455de2bb4d1c92a3ff2cd3e6")
        ),
        pack(
            "tt-ba", ["tt", "ba"],
            compressed: Pin(bytes: 37_754_681, sha256: "3417ec872ce7cd9fff0935534a01d788d05b66d5c3e1b6c84f2b46d020442052"),
            expanded: Pin(bytes: 42_248_672, sha256: "ec7282b816c9a8f2086b3ca97ee88a585f14b576c27fed3679b79039700b326c")
        ),
        pack(
            "uz", ["en", "uz-Latn", "uz-Latin-Russian", "uz-Cyrl"],
            compressed: Pin(bytes: 34_192_838, sha256: "28593eb4d94907077162a508c3953913e25ee1ae7e1c49888812e86e4a955546"),
            expanded: Pin(bytes: 39_151_265, sha256: "1d792a998e99f902e9fb5222efcbf9c0672bcd933f7b547f796dc5e29586058a")
        ),
        pack(
            "vi", ["vi"],
            compressed: Pin(bytes: 36_794_068, sha256: "57435cb0ccc03aabd571b15fe550dcb5474f7abc75d4e7f541aaa7d5cf6d25fe"),
            expanded: Pin(bytes: 41_179_177, sha256: "6c4f2ad58ad6444bae8c636c98d0ed6ef8305f266bac5769d948dcb366ade31f")
        ),
        pack(
            "yue", ["yue"],
            compressed: Pin(bytes: 39_728_127, sha256: "8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e"),
            expanded: Pin(bytes: 44_359_429, sha256: "a1976fee77ded43003a17bfd6c77645b264c79b3d09543e2bb07d26fa648132c")
        ),
        pack(
            "zh", ["zh-Hans", "zh-Hant"],
            compressed: Pin(bytes: 37_248_428, sha256: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59"),
            expanded: Pin(bytes: 49_852_403, sha256: "77e634e6b16298862169df056b9f279dc9d4fd13f982eccc4f690c86a35e1bdd")
        ),
    ]

    struct Pin: Codable, Equatable, Sendable {
        let bytes: Int64
        let sha256: String

        func matches(_ url: URL) -> Bool {
            GGUFDownloader.size(of: url) == bytes && (try? LocalModelReceipt.sha256(of: url)) == sha256
        }
    }

    struct Artifact: Codable, Equatable, Sendable {
        let filename: String
        let compressed: Pin
        let expanded: Pin

        var downloadURL: URL? {
            URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/\(revision)/models/\(filename).gz")
        }

        // Separate generations so even a crash between the two renames
        // cannot change the files named by an older receipt.
        var fileURL: URL { directory.appendingPathComponent(expanded.sha256).appendingPathComponent(filename) }
        var partialURL: URL { directory.appendingPathComponent(compressed.sha256 + ".gz.partial") }

        var remainingBytes: Int64 {
            if GGUFDownloader.size(of: fileURL) == expanded.bytes { return 0 }
            let have = GGUFDownloader.size(of: partialURL) ?? 0
            return have <= compressed.bytes ? compressed.bytes - have : compressed.bytes
        }
    }

    struct Receipt: Codable, Equatable {
        let id: String
        let revision: String
        let languages: [String]
        let model: Artifact
        let vad: Artifact
    }

    static var directory: URL {
        FileLayout.appSupportRoot.appendingPathComponent("Models/TinyASR", isDirectory: true)
    }

    /// The receipt is a commit marker. Only compiled pins ever supply paths.
    public static func isInstalled(_ pack: Pack) -> Bool {
        // Even the longest current receipt is under 1 KiB. Bound this UI
        // read in case the receipt itself was overwritten with a model.
        guard GGUFDownloader.size(of: pack.model.fileURL) == pack.model.expanded.bytes,
              GGUFDownloader.size(of: pack.vad.fileURL) == pack.vad.expanded.bytes,
              let size = GGUFDownloader.size(of: pack.receiptURL), size <= 4096,
              let data = try? Data(contentsOf: pack.receiptURL),
              let stored = try? JSONDecoder().decode(Receipt.self, from: data)
        else { return false }
        return stored == pack.receipt
    }

    /// Called by the runtime off the main actor immediately before each load.
    public static func verifiedFiles(_ pack: Pack) throws -> (model: URL, vad: URL) {
        guard isInstalled(pack), pack.model.expanded.matches(pack.model.fileURL),
              pack.vad.expanded.matches(pack.vad.fileURL)
        else {
            throw TranscriptionError.modelUnavailable(
                model: "tinyasr/\(pack.id)", detail: "Download the TinyASR pack and speech detector again."
            )
        }
        return (pack.model.fileURL, pack.vad.fileURL)
    }
}
