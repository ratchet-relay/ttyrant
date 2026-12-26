// swift-tools-version:6.2

// shiki-swift as TTYrant builds it: the TextMate tokenizer and the copy of
// Oniguruma it needs, and nothing else. See VENDORED.md for where it came from.

import PackageDescription

let package = Package(
    name: "shiki-swift",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ShikiCore", targets: ["ShikiCore"]),
    ],
    targets: [
        // The lists are upstream's: the excluded files are included by others.
        .target(
            name: "COniguruma",
            path: "Sources/COniguruma",
            exclude: [
                "LICENSE.txt",
                "unicode_egcb_data.c",
                "unicode_fold_data.c",
                "unicode_property_data.c",
                "unicode_property_data_posix.c",
                "unicode_wb_data.c",
            ],
            sources: [
                "ShikiOnig.c", "ascii.c", "big5.c", "cp1251.c", "euc_jp.c", "euc_jp_prop.c", "euc_kr.c", "euc_tw.c",
                "gb18030.c", "iso8859_1.c", "iso8859_2.c", "iso8859_3.c", "iso8859_4.c", "iso8859_5.c", "iso8859_6.c",
                "iso8859_7.c", "iso8859_8.c", "iso8859_9.c", "iso8859_10.c", "iso8859_11.c", "iso8859_13.c",
                "iso8859_14.c", "iso8859_15.c", "iso8859_16.c", "koi8_r.c", "onig_init.c", "regcomp.c", "regenc.c",
                "regerror.c", "regexec.c", "regext.c", "reggnu.c", "regparse.c", "regsyntax.c", "regtrav.c",
                "regversion.c", "sjis.c", "sjis_prop.c", "st.c", "unicode.c", "unicode_fold1_key.c",
                "unicode_fold2_key.c", "unicode_fold3_key.c", "unicode_unfold_key.c", "utf8.c", "utf16_be.c",
                "utf16_le.c", "utf32_be.c", "utf32_le.c",
            ],
            publicHeadersPath: "include",
            cSettings: [.headerSearchPath(".")]
        ),
        .target(name: "ShikiCore", dependencies: ["COniguruma"]),
    ]
)
