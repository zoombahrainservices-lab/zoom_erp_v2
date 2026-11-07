// Checksums recorded in _sqlx_migrations on zoom_accounting. A changed byte in an applied
// migration, including a line ending, stops the runner on every existing database, so new
// behavior belongs in a new migration file.
const APPLIED: &[(i64, &str)] = &[
    (
        1,
        "2063db9ebc2afd4830cf2d120155688794b2230d8f27b938f853ad9db57d23f5e1f95563685479a2c5a98f992e5ee02a",
    ),
    (
        2,
        "7276641ae3ed57a8a0e1efebc49782766d279eae9dde4fa5ea9dae498112d42c121c5ca4b37ea1c2ec511d516854abd8",
    ),
    (
        3,
        "64dab65549f5ec2a0e078c570ee3b634588f41f008bb16d7761113f788c33524faf0afee817bec1497ed92ef71e0109d",
    ),
    (
        4,
        "90f89d25e78589d479e85488b78f95508d9f5d6a0a6786e56facbba26e890dc836763176a8741859eb20a13d30dedee7",
    ),
    (
        5,
        "4983d4115814f9e185393848a2ef72befadda65c859575f41236b3e91dddd37b5f1f5e6d3b1bf1a3495775e82053222a",
    ),
    (
        6,
        "177fb14dc93b41886d73b17720e732b799a1fee5327ffecd642318bcb73f15967a531b59b1ff98447fca3969d064474a",
    ),
    (
        7,
        "628b756ec00ed948c5bc45b16f819bce75dc6ed26d63424677778c37228c434c7024b99e687669963639eca8da90cacf",
    ),
    (
        8,
        "1afa19d17129db58d0a33e3db35d5ed8f043467e8839d9e87a44366dbbdf59b766ca1c5b3e02fa2b03b87833f3830291",
    ),
    (
        9,
        "d235b66eb3b4dae77fbee298b3665763bdbaf805aeb20600edb0355f9bc9fa1f12055cba42642cc07db11b0fb2f0ed3b",
    ),
    (
        10,
        "129f8a6ecc0b7a9f416de29518ba4fe1a9855483a7231009b802b06c50413d012e227c3039bdf6f2c7ab9a1e1895b738",
    ),
    (
        11,
        "e31e4214db9130c19b7d12037d5e32d4eac69c694ac8c7dddb9aa8b5f7f00ccc83283d6ce3a7f2018765f7d42da31800",
    ),
    (
        12,
        "170ea9607d6847e7b5674feedaf922c0ef0320e5e5af72da66cf0cf8fcf6f6cb5655434d4d07bf22a03a0e63d423945c",
    ),
    (
        13,
        "7d59528760b6eacc3d25c97bfc2c9c4ed6a1cb0c23c2ad4bae715915e85aa1760e55470e0e125d9910246bf1c7629a31",
    ),
    (
        14,
        "19daa1ff53913ae6e9825b3c8349049c0c262a40985ef184f8210e850a0ccf2557f58fbd6798ed8958f6a7679e6bd5f4",
    ),
    (
        15,
        "ae2d3a33e807d411a0138e0fd230e97b597a9b097e183ec3c6abebd8c45f198d3ee8d1d7db2ba22827308b1fd5578c0d",
    ),
    (
        16,
        "6196ec53b82f3018893178d13eb7917390f8fad5ed571be5af7fd33b86d694070469c0c1c326c4ec46f9f3c3daf5209f",
    ),
    (
        17,
        "d403611957c0fe0107a13e91708d0c7b44cd116ae587871a586b23e9dc8d67216e48576334483a65d87422756238a6a9",
    ),
    (
        18,
        "c1ba84d4eddf34d8622726584e8b82d643a0201ab024d7fd2ba410b8a851b00482dd16009dfc1165eba5b9543b09b6e4",
    ),
    (
        19,
        "0d62fdc81133f85affd07916b558e82821782951993a47a141d312581d5a6002877c718bae3aca90ae1cfdda5f6bda97",
    ),
    (
        20,
        "bf89002a9269b1e35b1f430a1d6d6627fe2a952594adaec3009df1c97b153431f2fcf91093534d4234ee17e948f2321b",
    ),
    (
        21,
        "3686234c4c742b4db3250c8efe0b92417b68edc464ac1111097969fb754ccd041f6eeb70cee459cc2f06dfd5b36cca10",
    ),
    (
        22,
        "7b53f054809459e349dff2909ca90dc50f032294be0af8003506c84a391d8a9eae7e3f7ed432fcc65aae1d1fce67b082",
    ),
    (
        23,
        "4356895d440e9f0e65e7bec90aed41e2e80cb1d157a3737f037fcf1689d464f4aa8cf57d8230b8cf47f5b72262551dce",
    ),
    (
        24,
        "5f682fa328a40a62020ade612d29cf824840ea0c132ccee0d230d97a607171a0323b5cc9b53b4542ba6f17009bfe2a7d",
    ),
    (
        25,
        "8d97eb565534a4990fe7fc8b1a7021c854e8eb89930440089c0c235b9a17fedd4dbd42ab15b17d253e1d13fdb70c73a2",
    ),
    (
        26,
        "ab96d3e84b434147e0a34db6b246643526173a825388fd4871d22ba7d73baec3d8072b925144452d6b1fcd331b810bb9",
    ),
];

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[test]
fn applied_migrations_keep_their_recorded_bytes() {
    let migrator = sqlx::migrate!("./migrations");
    let embedded: Vec<(i64, String)> = migrator
        .iter()
        .map(|migration| (migration.version, hex(&migration.checksum)))
        .collect();

    for (version, recorded) in APPLIED {
        let found = embedded
            .iter()
            .find(|(embedded_version, _)| embedded_version == version)
            .unwrap_or_else(|| panic!("migration {version} is missing from backend/migrations"));
        assert_eq!(
            &found.1, recorded,
            "migration {version} no longer has the bytes recorded by the applied databases"
        );
    }

    let latest_applied = APPLIED.last().map(|(version, _)| *version).unwrap_or(0);
    for (version, _) in &embedded {
        assert!(
            *version > latest_applied || APPLIED.iter().any(|(applied, _)| applied == version),
            "migration {version} was inserted below the latest applied version {latest_applied}"
        );
    }
}
