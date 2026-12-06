// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:typed_data';

// MLKem768 is internal to the vendored dartssh2 package.
// ignore: implementation_imports
import 'package:dartssh2/src/kex/ml_kem.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/digests/sha256.dart';

// Official NIST ACVP FIPS 203 ML-KEM-768 known-answer vectors from
// usnistgov/ACVP-Server (`ML-KEM-keyGen-FIPS203` and
// `ML-KEM-encapDecap-FIPS203`).

const _acvpKeyGenVectors = [
  (
    tcId: 26,
    dHex: '662f991d44c84d2580dd89393968ec2ddd33b905195c3596ec5293cd714f78cb',
    zHex: 'c843f5583d31b7593c28859da3a127764d124352b6a7cc5b87d74ffc22894e05',
    ekSha256Hex:
        '1d36fae0368a910719b0a7f18524d0c4d4bad9f531a6b83d1b61ad2c37e1b165',
    dkSha256Hex:
        'c9080ab64d442e821563837d4212f611ee0f7cdeca271e7f9623a4c7dd2c5a6a',
  ),
  (
    tcId: 27,
    dHex: '114f6e375c8201cc037e3ce2d216cf42f6a7735c4658375fe5ac3c697d487073',
    zHex: '2c8bf6441a8488118b48fe0c8ec4bd4cd0d10f69642d41089488bbe5948d1402',
    ekSha256Hex:
        'eed5e021198e42d9377bdea151e5058aa6bde31175434d011405f915e6d2015e',
    dkSha256Hex:
        'cb323f4adfbd38964ad902f6870a79994015a1ef9eeb06c590b138a48ceaa530',
  ),
];

// ML-KEM-encapDecap-FIPS203 tgId 2, tcId 26 (encapsulation AFT).
const _acvpEncapEkBase64 = '''
AYofweK9LIYJnKFVgRFmHfyIgyQZy+sJ5TU8DSEP57hGCAeTj2lCR7mrWfMCQQiEhYatJ+N2
/Eq8o2owBGMBW0cOgZq9baRRoAyhpMqF/ascNIsGQMA/ZCJeR1lX5RXCCRxMe3wDB2Yqc0zJ
w5ptvzCFp6Zxy8ReQSRWDUuazvmby/Q2T7We9yW/fmjEHMUt33iKtwwIvLhyNEJIS9tOrThj
o8zDhcg9RmqsGSCoJcEgg4QFn6w1NRbNJZy6W7E/gFLKicTIzwMpBkQtYjw/rQIRKhdldtwK
88Kw9SyzPWkXjQnOulKmQch7ITOMZvGw+MejnORqTDMEfwpdDzSzhXRh3Ac+O0yOc+RTyOCf
nCsoPTSeMEyNH0pztFAmuEd+IXoLooZpQQuROSjM2wOu/QyLSuXIxBZeGALDNNaPU/W/2Gqh
70Mug7irNBV6J+eCN8gbpwyO0hgn/ihJxScfRDIYsRK0/sZglbdKZMupqcB3E/zGRgJXhxgt
A1ieIJpetnGDO+pZ9kk/pGQzk+NFeeiK7UTFu3fJ/WuPTiFCJ/gl+OIhNVMNlMGewwlQnaCU
+bOpJyEXYXEy0PFsfXi7VhRbO9Jr4zrGg3mk74G/NIvG9PkXjEqFQRtc68wC3hDA2xM7K2TJ
YVS0zki7d6yxMPMAX5CBDkqMAsqBqReKGdgc06EgkgCIsYMilimAoMN2fUmlspMT6MZYdWdX
dPWzTCoqA6wqsRWV6uQ+HSw9X8dT2kVM+8o2AaunoTDP+EpuqCUm/ajC4mejngVM5DFn47ep
C2CIZGx4bgo8DUpODSQnnKhX8FOe3golNqy9H+JdsQWhdLq7L1tGLvBbS2GBjbYNJhqVc3sG
WcN20lifeHofUYfOoNRFeBkoKayMuQid1dleAziOhmAClIaaiLhYPEnDATp6kBKZeqMUQUCa
ZMYRVBw+cLVdKPqD3UttAqszFHJPsrYLOPXNtvZH7AZ8gGl7i/G38KuHU5GdkLJJZkl9Lka2
lSlmz7ykMpa6TtIVFPmRrvcFo5oC7+htHcVHYixIF2cWVlA2/1SSN1ghjsCHL6BkM4Kj/lOS
yzJrR7zBPVoWlWyTMwtE9DRTFLXICtwA40J7o6YrOeVXl4FZH3GSXHu+JGoKrhGbGGV1H+sn
0oC9MWATACSWufeSmGmzCPdsxVkKlvVLsNrCijI4MaJRsuZdo0FScukbsDRTtxJ1vuyZcxiw
jDJySCCKnXuj2OlNXzHB9PBHbcSK1Uc/tmYiQ9ccmTmSbWeD93S9cjcYiwtYW0MV+iCbLniY
D/hYY3LLkmoO2XoBitHD4IIKu7Bdl+bPf0KxYNh04nA3FjpinSsehIUc7ieTcgET+vi3n6Or
8jJEi3HLpukxEgvOqhNj+2eJhaIIArxvtaLIRrocQEy+ChudpsSCsAoojfEdR8kGrsYygbFw
53W8dVWlD0nIyuNpi7NypEckKsIqg2zEUZt7U7oewCtYOkMg85pO4qyA2plOmJyMiIkcIscg
wucA2KQ9hZocMCtYujGowOCry7u1dibLauoPmJjD2Z13VL2up8B7IfI7iZ2wlTnkoCE=
''';
const _acvpEncapMHex =
    'e6fdbf2bfa64beeac0fc8b546bdf79004a222e0aa372258f1f403246603258de';
const _acvpEncapCSha256Hex =
    'bae62bf4f1e6fbdab0942c3fba15d785e21b7eec37d82ed4bfce24baddc91a70';
const _acvpEncapKHex =
    '35ef26ba6059871449db4367b76aac203869e75362f6e6af7864af6e0de22c88';

// ML-KEM-encapDecap-FIPS203 tgId 5, tcId 86 (valid decapsulation VAL).
const _acvpDecapValidDkBase64 = '''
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
qJ8bBQ+o/wHS1/8k77xwNswBXFgQRDNT
''';
const _acvpDecapValidCBase64 = '''
iJ6KkYtQ0KySq3W4bRybtSf4mW1gEBM5B7alp6tOEr4OxFT1A9+uX1h/urVQmEzk0Fa4uNBX
S9+a0WVvgEX6McuuDTPH4un8uYEF1qLevVcSaHPY7sXlHzZqhkXy1pDlVajWXudlfwLoVq35
MfO+9NxUO23w3T2+eA5tWdTk2k0GNm/Dq8yS4Wm4r47HNfRXrBmblWStd2Z+Mse2ZT4Dmyx7
AiSIxYqvxtiSA3bcJ5LjbhiqKLpoSH6Sh7iDqZWgsS8dL+8eB5hk6DTSIU1CKFP7lqf4fMci
mPYPJn5sBQdq5n82STAzxFfWJOiI34t7phWdaCxQEsYd1jw88qBPDOtQQMUxbE6grMVbumol
5Pzha1RsR/9wUNaRyCTESS6d5vv2XzgFjLgSO5iQipNgW15iS90CyYPZEen6OXEJmYR37Ckg
fackEBu8LCQMofciRv3Kv7uUkfTv5k4waT4Wq0UWuhpgP8M1+jC1rrZtBIWtnJgPMBGjxBEx
nzX0Bg7MNoZTTbnGbapPI2iSAYXmPGpAdzkC2/GeGrV+w6Y7BI90TRKLPZBiPWGb86j9AP8T
7RuMJpZOVTPE/jhIapsDVzVZH0+a+pcAdyvzAyDp9jYBUO9xvcyZfNgghN68JuMpkFEsgtf2
WDlpX1OVodJc5UMCLmWzdt82dZ7aD4ESmmvBOH6k/iN5uNpWtqRNU6hZ+9K6uN0771Ckmijx
ZosFOYPXJ710TAfgCOkTD7Qmudyc00zpoEzb2qX+DkY1dRVeLQNCOX+XvxICw9eSZLzd0OKS
K0rcYXFmnNb57Zc6x/QqaPwlDieNa1X3CCCSHPOzwNSVTA6HgeafivHTUWdnAZRkksIF7mUo
f9Zp1LiSS5mrfH2ndEm6t/FAFVQNnVlAJud5uCCfhDVwmcAZigBWwtlQ8eGQLH1RVmNo6Xe+
R7OH010aOnXX0j9DTFnCKSRqZP+X9VeSo3twgn93Im5/yu96/83sRNzExEl52ke7y4aiaot5
53NvxkoKn06kb+ynU+kE+lXVXFXlhuJ1T4PopDiHWObjWrd9ATF5dFD+r30BZPu6gRdc91SG
8PZbdIK+H9zPu4MV8xm/41r4IqnfRgBjMIxr3saqvd8HEI1MYWhlYI+ZRiaxEIGAkeLg62mZ
dGGu7U4tV7zAIJMSfRpzIN+Yczd/Vy57oj61UWYHxAUhaCQ7gKT+LwbBo5FcM+zEKE/2lWZO
Mu8QuhCehN9JXGYVMW8XhMdZSFKBKc9U4VCjou5nEXsSbCG3QCUm3ywtK9sn8wHMhbE47eh/
KAFNYQH6+WiaUfBiGhtqWXxASNX0SJvyN+DHEm/NDfCWA20ZleubhAStMEt9xF82q4sao3bw
qEI83vhIGI5M3XXV6iGdm1jZPPb05cJ1Agt5MKhvcYB89iTP0GbdJ+sKpC91VOiyG9qi0C0x
neKkW9kM5dE=
''';
const _acvpDecapValidKHex =
    'b7b86cecd1b330e902fa7f1b444d128ad918270b188c8444d84ffa2c0d72b936';

// ML-KEM-encapDecap-FIPS203 tgId 5, tcId 87 (modified ciphertext VAL).
const _acvpDecapInvalidDkBase64 = '''
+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
1fFTlkpOQEETzbhgVx9dbC4Zd1A18csq
''';
const _acvpDecapInvalidCBase64 = '''
bGfpd7A8qXry4/YghQgCMP8NP9QGQZZiNrHNDGSyjLmH19az7uDHm9H7GB+HiM4S2V8JUXER
nelfVo7Q36yNw00tRn+XTgtcFnsQD5vHqel7F6J1NgmhQA5OkTmW1MqrQoJjYT8Jl40JBhG3
NueHx+EV8WHUcZwdo9joguUcCvDNDjqvJ0Cn4t+as8vwIdR+lMVklIrX3MwOEnSFTvwaGqt5
iR9e85VfkZs3QVQG383lfok3fYPbcrTtKhGvArlkGajbKANbUB9X/uXB3YpnZuUEiQIKZCrZ
h5ezv2dEG181WBgg4rAf5U+1r9BDA1qdEBSeBtFrvQckdt9rXkvLYdwkT1wWox6/DTBwT3c9
ViUKmDsJhjW8BbN3JDpqc7z6YP4CT6G6JJYFfM1KjZP+RGmSLxBpjY8dM65JF5PSgB2snwBB
eJsdjiY7ICpWV13gUnu2eefrScutEsVwgvPIjiYDO0MMujQA5VsT0XzIfeX3EsevS4zEGNoc
0tXLcFgEoIjsY/0wyzWte1Yos0PQR7PbEFhgJws349Z+j841+5XpypIjJ/MyQjJw/IEMPFke
qA+AhceXw03bwOibBXKj/psZpCFX0eD1spn7iGu9LGes3WVmgvVW65sXmOjs4ERt1k0zO1L8
3ndq/4dyJmn1Hox/09AG8BTIiD4psjbqlgtb691y2LfgDXZKrbCBXEtR4ijokcI7QAk4L+Ad
D7M7TbpZsNEahA6/P4AXzvMT5B9KUt7ojeZDeI5iMu2Qmpjza+zU0maHQ+/KaMMjq3v0FbVn
AKO9piE0Y0i60/jSRNcpC8PWWwaWo2G2ZVQ4aZs7Zvc+ozdG8WJ0LbG4rbiY68PSK/vWy2II
Q1Ay8hHi9jh6Eg+eETPdrAdYCjsHpOxHaBbW4+nMdMUm4tf0mTp1bp7kNu0zjfG3Twpo+BAy
U4kZWResXyf10wnFmNVOxBZOJvQRlBI7h3uHBAfM2j9YHpFFncuF+TVK1PGc3/PY2pZackJW
zvSqLVNEcLgY/sdS4/VoSsLIbAUo0nTNiyVx28O8Rm2H+FBpMp8PEvifEThaX+K09fj5HmqN
/tCKP2Kw8I2aryIPBiWOjfdU3Pkn44QB2AK/2oPdBFfV1GYMfva8MXFRQX3ccysmjxJcXEwm
CDkw7XDfiTh/KOURRCzryoLpYMVmEqrfLmPR8lbnxad6BunwL6wGcq5QclJMtvobn7UzQlIY
r1vZkmCcef9MwACVojNqfLryU8jZ+jArPCtSLJgJSTbbIJa/czD/W2dASKefwLfTDwj1vJc+
4FCw3dqmzH+HPyYsV1JfmoOuKNrBhaTl2LNGiA2Qh73gfnxCA+S2FqMMSpMCYAKS69fEfZ9y
oKUgyt7+0L4ZpRtucjY4EoKiWGEON7jJVh9yWmpcuJX89KmA1EfLhY3iB/5ULKddKWU5nHtO
yU39w31EkZc=
''';
const _acvpDecapInvalidKHex =
    '41560743cde4c33804bc96a9ffb50b03fc52c5fc86240e975951496234733037';

Uint8List _decodeHex(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _decodeBase64(String b64) =>
    base64Decode(b64.replaceAll(RegExp(r'\s+'), ''));

String _sha256Hex(Uint8List bytes) => SHA256Digest()
    .process(bytes)
    .map((b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

void registerDomainServicesMlKemKatTests() {
  group('ML-KEM-768 FIPS 203 known-answer vectors', () {
    test(
      'keyGen matches NIST ACVP expected encapsulation and decapsulation keys',
      () {
        for (final vector in _acvpKeyGenVectors) {
          final pair = MLKem768.generateKeyPairFromSeed(
            _decodeHex(vector.dHex),
            _decodeHex(vector.zHex),
          );
          expect(
            pair.encapsulationKey,
            hasLength(MLKem768.encapsulationKeyLength),
          );
          expect(
            pair.decapsulationKey,
            hasLength(MLKem768.decapsulationKeyLength),
          );
          expect(
            _sha256Hex(pair.encapsulationKey),
            equals(vector.ekSha256Hex),
            reason: 'keyGen tcId ${vector.tcId} ek mismatch',
          );
          expect(
            _sha256Hex(pair.decapsulationKey),
            equals(vector.dkSha256Hex),
            reason: 'keyGen tcId ${vector.tcId} dk mismatch',
          );
          expect(
            MLKem768.isValidEncapsulationKey(pair.encapsulationKey),
            isTrue,
          );
          expect(
            MLKem768.isValidDecapsulationKey(pair.decapsulationKey),
            isTrue,
          );
        }
      },
    );

    test(
      'encapsulation matches NIST ACVP expected ciphertext and shared secret',
      () {
        final ek = _decodeBase64(_acvpEncapEkBase64);
        expect(MLKem768.isValidEncapsulationKey(ek), isTrue);

        final result = MLKem768.encapsulateWithRandomness(
          ek,
          _decodeHex(_acvpEncapMHex),
        );
        expect(result.ciphertext, hasLength(MLKem768.ciphertextLength));
        expect(_sha256Hex(result.ciphertext), equals(_acvpEncapCSha256Hex));
        expect(result.sharedSecret, equals(_decodeHex(_acvpEncapKHex)));
      },
    );

    test('decapsulation matches NIST ACVP expected shared secret for valid ciphertext', () {
      final dk = _decodeBase64(_acvpDecapValidDkBase64);
      final ciphertext = _decodeBase64(_acvpDecapValidCBase64);
      expect(MLKem768.isValidDecapsulationKey(dk), isTrue);

      final sharedSecret = MLKem768.decapsulate(dk, ciphertext);
      expect(sharedSecret, equals(_decodeHex(_acvpDecapValidKHex)));
    });

    test('decapsulation returns NIST ACVP implicit-rejection secret for invalid ciphertext', () {
      final dk = _decodeBase64(_acvpDecapInvalidDkBase64);
      final modifiedCiphertext = _decodeBase64(_acvpDecapInvalidCBase64);
      expect(MLKem768.isValidDecapsulationKey(dk), isTrue);

      final rejectedSecret = MLKem768.decapsulate(dk, modifiedCiphertext);
      expect(rejectedSecret, equals(_decodeHex(_acvpDecapInvalidKHex)));

      // Tampering a valid ciphertext must silently yield a different secret.
      final validDk = _decodeBase64(_acvpDecapValidDkBase64);
      final tamperedCiphertext = _decodeBase64(_acvpDecapValidCBase64)
        ..[0] ^= 0x01;
      final tamperedSecret = MLKem768.decapsulate(validDk, tamperedCiphertext);
      expect(tamperedSecret, hasLength(MLKem768.sharedSecretLength));
      expect(tamperedSecret, isNot(equals(_decodeHex(_acvpDecapValidKHex))));
    });

    test('input validation rejects non-canonical keys, corrupted H(ek), and bad lengths', () {
      // FIPS 203 §7.2: every 12-bit coefficient in t-hat must be < q (3329).
      final nonCanonicalEk = _decodeBase64(_acvpEncapEkBase64);
      // Set first 12-bit little-endian coefficient to 3329 (0x0d01).
      nonCanonicalEk[0] = 0x01;
      nonCanonicalEk[1] = (nonCanonicalEk[1] & 0xf0) | 0x0d;
      expect(MLKem768.isValidEncapsulationKey(nonCanonicalEk), isFalse);
      expect(() => MLKem768.encapsulate(nonCanonicalEk), throwsArgumentError);

      // FIPS 203 §7.3: embedded H(ek) at offset 768*3+32 must match H(ek).
      final corruptedDk = _decodeBase64(_acvpDecapValidDkBase64);
      corruptedDk[768 * 3 + 32] ^= 0x01;
      expect(MLKem768.isValidDecapsulationKey(corruptedDk), isFalse);
      expect(
        () => MLKem768.decapsulate(
          corruptedDk,
          _decodeBase64(_acvpDecapValidCBase64),
        ),
        throwsArgumentError,
      );

      expect(
        () => MLKem768.encapsulate(
          Uint8List(MLKem768.encapsulationKeyLength - 1),
        ),
        throwsArgumentError,
      );
      expect(
        () => MLKem768.decapsulate(
          _decodeBase64(_acvpDecapValidDkBase64),
          Uint8List(MLKem768.ciphertextLength - 1),
        ),
        throwsArgumentError,
      );
    });
  });
}
