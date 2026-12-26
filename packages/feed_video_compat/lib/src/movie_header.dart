part of 'matroska.dart';

// Legacy Main-profile writers left version and level zero, including the
// parameter sets. Only accept 8-bit 4:2:0, 4-byte lengths and one VPS/SPS/PPS.
// Select a level for the bounded picture size and rate and re-escape each RBSP.
Uint8List _repair(Uint8List config, int levelIdc) {
  _require(
    config.length >= 23 &&
        config[0] <= 1 &&
        config[1] == 1 &&
        config[12] == 0 &&
        config[16] & 3 == 1 &&
        config[17] & 7 == 0 &&
        config[18] & 7 == 0 &&
        config[21] & 3 == 3 &&
        config[22] == 3,
  );
  final header = config.sublist(0, 23)
    ..[0] = 1
    ..[12] = levelIdc;
  final out = BytesBuilder();
  var i = 23;
  for (var type = 32; type <= 34; type++) {
    _require(i + 5 <= config.length);
    _require(config[i++] & 63 == type && config[i++] == 0 && config[i++] == 1);
    final size = config[i++] * 256 + config[i++];
    _require(size >= 2 && i + size <= config.length);
    final nal = config.sublist(i, i + size);
    i += size;
    _require((nal[0] >> 1) & 63 == type);
    final raw = <int>[];
    for (var j = 0; j < nal.length; j++) {
      if (j >= 2 && nal[j] == 3 && nal[j - 1] == 0 && nal[j - 2] == 0) continue;
      raw.add(nal[j]);
    }
    if (type == 32) {
      _require(raw.length >= 4);
      header[21] = (((raw[3] >> 1) & 7) + 1) << 3 | (raw[3] & 1) << 2 | 3;
    }
    if (type != 34) {
      final level = type == 32 ? 17 : 14;
      _require(raw.length > level && raw[level] == 0);
      raw[level] = levelIdc;
    }
    final escaped = <int>[];
    var zeros = 0;
    for (final b in raw) {
      if (zeros == 2 && b <= 3) {
        escaped.add(3);
        zeros = 0;
      }
      escaped.add(b);
      zeros = b == 0 ? zeros + 1 : 0;
    }
    _require(escaped.length <= 65535);
    out.add([
      128 | type,
      0,
      1,
      escaped.length >> 8,
      escaped.length & 255,
      ...escaped,
    ]);
  }
  _require(i == config.length);
  return Uint8List.fromList([...header, ...out.takeBytes()]);
}

class _Boxes {
  final data = ByteData(6 * 1024 * 1024);
  int pos = 0;
  void u16(int n) {
    data.setUint16(pos, n);
    pos += 2;
  }

  void u32(int n) {
    data.setUint32(pos, n);
    pos += 4;
  }

  void words(List<int> values) {
    for (final n in values) {
      u32(n);
    }
  }

  void bytes(List<int> values) {
    data.buffer.asUint8List(pos, values.length).setAll(0, values);
    pos += values.length;
  }

  void name(String s) => bytes(s.codeUnits);
  void box(String id, void Function() body) {
    final start = pos;
    pos += 4;
    name(id);
    body();
    data.setUint32(start, pos - start);
  }

  void matrix() => words([65536, 0, 0, 0, 65536, 0, 0, 0, 1 << 30]);
  void language(String code) {
    if (!RegExp(r'^[a-z]{3}$').hasMatch(code)) code = 'und';
    u16(code.codeUnits.fold(0, (v, c) => (v << 5) | (c - 96)));
    u16(0);
  }
}

extension _MovieHeader on MatroskaMovie {
  Uint8List _buildHeader() {
    final b = _Boxes();
    final textData = BytesBuilder();
    final chunks = <int>[];
    final captions = <int>[];
    final duration = _duration;
    b.box('ftyp', () {
      b.name('isom');
      b.u32(512);
      b.name('isomiso2mp41');
    });
    b.box('moov', () {
      b.box('mvhd', () {
        b.words([0, 0, 0, 1000, duration, 65536, 1 << 24, 0, 0]);
        b.matrix();
        b.words([0, 0, 0, 0, 0, 0, 3 + _text.length]);
      });
      var id = 0;
      void track(
        String type,
        int scale,
        int length,
        String language,
        void Function() describe,
        void Function() samples,
      ) {
        final video = type == 'vide', audio = type == 'soun';
        final delay = audio ? (_audioDelayNs * scale / 1e9).round() : 0;
        final start = video ? _videoStartMs : 0;
        _require(length > delay);
        final ms = (1000 * (length - delay) / scale).round();
        b.box('trak', () {
          b.box('tkhd', () {
            b.words([
              video || audio ? 3 : 2,
              0,
              0,
              ++id,
              0,
              ms + start,
              0,
              0,
              video
                  ? 0
                  : audio
                  ? 1
                  : 3,
              audio ? 1 << 24 : 0,
            ]);
            b.matrix();
            b.u32(video ? _width << 16 : 0);
            b.u32(video ? _height << 16 : 0);
          });
          if (start > 0 || video && _lead > 0 || delay > 0) {
            b.box(
              'edts',
              () => b.box(
                'elst',
                () => b.words([
                  0,
                  start > 0 ? 2 : 1,
                  if (start > 0) ...[start, 0xffffffff, 65536],
                  ms,
                  video ? _lead : delay,
                  65536,
                ]),
              ),
            );
          }
          b.box('mdia', () {
            b.box('mdhd', () {
              b.words([0, 0, 0, scale, length]);
              b.language(language);
            });
            b.box('hdlr', () {
              b.words([0, 0]);
              b.name(type);
              b.words([0, 0, 0]);
              b.bytes([0]);
            });
            b.box('minf', () {
              if (video) {
                b.box('vmhd', () => b.words([1, 0, 0]));
              } else if (audio) {
                b.box('smhd', () => b.words([0, 0]));
              } else {
                b.box('nmhd', () => b.u32(0));
              }
              b.box(
                'dinf',
                () => b.box('dref', () {
                  b.words([0, 1]);
                  b.box('url ', () => b.u32(1));
                }),
              );
              b.box('stbl', () {
                b.box('stsd', () {
                  b.words([0, 1]);
                  describe();
                });
                samples();
              });
            });
          });
        });
      }

      void offsets(List<_Chunk> list) {
        b.box('stco', () {
          b.words([0, list.length]);
          chunks.add(b.pos);
          for (final item in list) {
            b.u32(item.offset);
          }
        });
      }

      track(
        'vide',
        _scale,
        _decodeTime(_video.length),
        'und',
        () {
          b.box(_avc ? 'avc1' : 'hvc1', () {
            b.words([0, 1, 0, 0, 0, 0]);
            b.u16(_width);
            b.u16(_height);
            b.words([72 << 16, 72 << 16, 0]);
            b.u16(1);
            b.pos += 32;
            b.u16(24);
            b.u16(65535);
            b.box(_avc ? 'avcC' : 'hvcC', () => b.bytes(_configuration));
          });
        },
        () {
          b.box('stts', () {
            if (_fps != 0) {
              b.words([0, 1, _video.length, _tick]);
            } else {
              b.words([0, _video.length]);
              for (var i = 0; i < _video.length; i++) {
                b.words([1, _decodeTime(i + 1) - _decodeTime(i)]);
              }
            }
          });
          b.box('stss', () {
            b.words([0, _sync.length]);
            b.words(_sync);
          });
          b.box('ctts', () {
            b.words([0, _pts.length]);
            for (var i = 0; i < _pts.length; i++) {
              b.u32(1);
              b.u32(_pts[i] - _decodeTime(i) + _lead);
            }
          });
          b.box('stsc', () => b.words([0, 1, 1, 1, 1]));
          b.box('stsz', () {
            b.words([0, 0, _video.length]);
            for (final c in _video) {
              b.u32(c.size);
            }
          });
          offsets(_video);
        },
      );
      final samples = _packets * _samples;
      final aac = _aac;
      if (aac != null) {
        track(
          'soun',
          _rate,
          samples,
          _audioLanguage,
          () {
            b.box('mp4a', () {
              b.words([0, 1, 0, 0, _channels << 16 | 16, 0, _rate << 16]);
              b.box('esds', () {
                b.u32(0);
                // MPEG-4 ES, DecoderConfig, AudioSpecificConfig and SLConfig.
                b.bytes([
                  3,
                  23 + aac.length,
                  0,
                  2,
                  0,
                  4,
                  15 + aac.length,
                  0x40,
                  0x15,
                ]);
                b.bytes(List.filled(11, 0));
                b.bytes([5, aac.length, ...aac, 6, 1, 2]);
              });
            });
          },
          () {
            b.box('stts', () => b.words([0, 1, _packets, _samples]));
            b.box('stsc', () => b.words([0, 1, 1, 1, 1]));
            b.box('stsz', () {
              b.words([0, 0, _audio.length]);
              for (final packet in _audio) {
                b.u32(packet.size);
              }
            });
            offsets(_audio);
          },
        );
      } else if (_audio.isNotEmpty) {
        track(
          'soun',
          _rate,
          samples,
          _audioLanguage,
          () {
            b.box('sowt', () {
              b.words([0, 1, 0, 0, 2 << 16 | 16, 0, _rate << 16]);
              b.box('chan', () => b.words([0, 101 << 16 | 2, 0, 0]));
            });
          },
          () {
            b.box('stts', () => b.words([0, 1, samples, 1]));
            b.box('stsc', () {
              b.u32(0);
              final count = b.pos;
              b.u32(0);
              var entries = 0;
              for (var i = 0; i < _audio.length; i++) {
                if (i > 0 && _audio[i].frames == _audio[i - 1].frames) continue;
                entries++;
                b.words([i + 1, _audio[i].frames * _samples, 1]);
              }
              b.data.setUint32(count, entries);
            });
            b.box('stsz', () => b.words([0, 4, samples]));
            offsets(_audio);
          },
        );
      }
      // Keep sparse timed text together so a seek doesn't fetch or decode
      // intervening sound just to find a subtitle from minutes earlier.
      for (final text in _text.values) {
        final start = textData.length;
        final sizes = <int>[], times = <int>[];
        void cue(int ms, [List<int> payload = const []]) {
          if (ms <= 0) return;
          times.add(ms);
          sizes.add(payload.length + 2);
          textData.add([payload.length >> 8, payload.length & 255]);
          textData.add(payload);
        }

        var at = 0;
        final cues = text.cues;
        for (var i = 0; i < cues.length; i++) {
          final c = cues[i];
          _require(c.start >= at && c.start < duration);
          cue(c.start - at);
          at = min(c.end, i + 1 < cues.length ? cues[i + 1].start : duration);
          cue(at - c.start, c.text);
        }
        cue(duration - at);
        track(
          'sbtl',
          1000,
          duration,
          text.language,
          () {
            b.box('tx3g', () {
              b.words([0, 1, 0]);
              b.u16(511);
              b.words([255, 0, 0, 0, 65536 + 16, 0xffffffff]);
              b.box('ftab', () {
                b.u16(1);
                b.u16(1);
                b.bytes([5]);
                b.name('Arial');
              });
            });
          },
          () {
            b.box('stts', () {
              b.words([0, times.length]);
              for (final t in times) {
                b.u32(1);
                b.u32(t);
              }
            });
            b.box('stsc', () => b.words([0, 1, 1, sizes.length, 1]));
            b.box('stsz', () {
              b.words([0, 0, sizes.length]);
              b.words(sizes);
            });
            b.box('stco', () {
              b.words([0, 1]);
              captions.add(b.pos);
              b.u32(start);
            });
          },
        );
      }
    });
    b.u32(8 + textData.length + _mediaSize);
    b.name('mdat');
    for (final at in captions) {
      b.data.setUint32(at, b.data.getUint32(at) + b.pos);
    }
    b.bytes(textData.takeBytes());
    _require(b.pos + _mediaSize <= 0xffffffff);
    for (final at in chunks) {
      final n = b.data.getUint32(at - 4);
      for (var j = at; j < at + 4 * n; j += 4) {
        b.data.setUint32(j, b.data.getUint32(j) + b.pos);
      }
    }
    return Uint8List.fromList(b.data.buffer.asUint8List(0, b.pos));
  }
}
