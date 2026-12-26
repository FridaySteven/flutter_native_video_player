import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// FFmpegKit 2.5.2 bundles FFmpeg 8 on both platforms. Only the documented
// prefixes below are accessed. All objects are allocated by FFmpeg itself.
final class _Packet extends Struct {
  external Pointer<Void> buffer;
  @Int64()
  external int pts;
  @Int64()
  external int dts;
  external Pointer<Uint8> data;
}

final class _Frame extends Struct {
  @Array(8)
  external Array<Pointer<Uint8>> data;
  @Array(8)
  external Array<Int32> lines;
  external Pointer<Pointer<Uint8>> planes;
  @Int32()
  external int width;
  @Int32()
  external int height;
  @Int32()
  external int samples;
  @Int32()
  external int format;
}

typedef _Handle = Pointer<Void>;
typedef _Free = Void Function(Pointer<_Handle>);

DynamicLibrary _library(String name) => Platform.isAndroid
    ? DynamicLibrary.open('lib$name.so')
    : DynamicLibrary.open('@rpath/lib$name.framework/lib$name');

final _codec = _library('avcodec');
final _util = _library('avutil');
final _resample = _library('swresample');

void _check(bool ok) {
  if (!ok) throw const FormatException('Unsupported AC-3 audio');
}

/// Limit virtual PCM to independent six-block frames. The layout and clock
/// must stay constant because the player can request any byte range first.
({int rate, int channels}) ac3Layout(
  Uint8List header, {
  required bool enhanced,
}) {
  _check(header.length >= 7 && header[0] == 11 && header[1] == 119);
  final bsid = header[5] >> 3;
  final rate = header[4] >> 6;
  _check(rate <= 1);
  final int mode;
  final bool lfe;
  if (enhanced) {
    _check(
      bsid > 10 &&
          bsid <= 16 &&
          header[2] >> 3 == 0 &&
          header[4] & 0x30 == 0x30,
    );
    mode = header[4] >> 1 & 7;
    lfe = header[4] & 1 != 0;
  } else {
    _check(bsid <= 8);
    mode = header[6] >> 5;
    final bit = switch (mode) {
      1 => 4,
      2 => 2,
      7 => 0,
      _ => throw const FormatException(),
    };
    lfe = header[6] & (1 << bit) != 0;
  }
  _check(mode == 7 && lfe || (mode == 1 || mode == 2) && !lfe);
  return (rate: rate == 0 ? 48000 : 44100, channels: mode == 7 ? 6 : mode);
}

/// One decoder per movie worker. No FFmpeg command sessions, intermediate
/// files or cross-thread pointers.
class Ac3Decoder {
  static const samples = 1536;
  static const bytes = samples * 4;
  final _context = calloc<_Handle>();
  final _frame = calloc<_Handle>();
  final _packet = calloc<_Handle>();
  final _swr = calloc<_Handle>();
  final _out = calloc<Pointer<Uint8>>();

  static final _send = _codec
      .lookupFunction<
        Int32 Function(_Handle, _Handle),
        int Function(_Handle, _Handle)
      >('avcodec_send_packet');
  static final _receive = _codec
      .lookupFunction<
        Int32 Function(_Handle, _Handle),
        int Function(_Handle, _Handle)
      >('avcodec_receive_frame');
  static final _convert = _resample
      .lookupFunction<
        Int32 Function(
          _Handle,
          Pointer<Pointer<Uint8>>,
          Int32,
          Pointer<Pointer<Uint8>>,
          Int32,
        ),
        int Function(
          _Handle,
          Pointer<Pointer<Uint8>>,
          int,
          Pointer<Pointer<Uint8>>,
          int,
        )
      >('swr_convert');
  static final _new = _codec
      .lookupFunction<
        Int32 Function(_Handle, Int32),
        int Function(_Handle, int)
      >('av_new_packet');
  static final _unref = _codec
      .lookupFunction<Void Function(_Handle), void Function(_Handle)>(
        'av_packet_unref',
      );

  final int rate;
  final int channels;
  final bool enhanced;

  Ac3Decoder._(this.rate, this.channels, this.enhanced);

  factory Ac3Decoder({
    required int rate,
    required int channels,
    required bool enhanced,
  }) {
    for (final (lib, name, expected) in [
      (_codec, 'avcodec', 62),
      (_util, 'avutil', 60),
      (_resample, 'swresample', 6),
    ]) {
      _check(
        lib.lookupFunction<Uint32 Function(), int Function()>(
                  '${name}_version',
                )() >>
                16 ==
            expected,
      );
    }
    final decoder = Ac3Decoder._(rate, channels, enhanced);
    try {
      decoder._init();
      return decoder;
    } catch (_) {
      decoder.close();
      rethrow;
    }
  }

  void _init() => using((arena) {
    final find = _codec
        .lookupFunction<
          _Handle Function(Pointer<Utf8>),
          _Handle Function(Pointer<Utf8>)
        >('avcodec_find_decoder_by_name');
    final codec = find(
      (enhanced ? 'eac3' : 'ac3').toNativeUtf8(allocator: arena),
    );
    _check(codec != nullptr);
    _context.value = _codec
        .lookupFunction<_Handle Function(_Handle), _Handle Function(_Handle)>(
          'avcodec_alloc_context3',
        )(codec);
    _frame.value = _util.lookupFunction<_Handle Function(), _Handle Function()>(
      'av_frame_alloc',
    )();
    _packet.value = _codec
        .lookupFunction<_Handle Function(), _Handle Function()>(
          'av_packet_alloc',
        )();
    _swr.value = _resample
        .lookupFunction<_Handle Function(), _Handle Function()>('swr_alloc')();
    _out.value = calloc<Uint8>(bytes);
    _check([_context, _frame, _packet, _swr].every((p) => p.value != nullptr));
    final set = _util
        .lookupFunction<
          Int32 Function(_Handle, Pointer<Utf8>, Pointer<Utf8>, Int32),
          int Function(_Handle, Pointer<Utf8>, Pointer<Utf8>, int)
        >('av_opt_set');
    void option(_Handle obj, String key, String value) {
      _check(
        set(
              obj,
              key.toNativeUtf8(allocator: arena),
              value.toNativeUtf8(allocator: arena),
              1,
            ) >=
            0,
      );
    }

    // Seed AC-3 dither from each packet, so a range has the same PCM bytes
    // whether requested after a seek or as part of sequential playback.
    option(_context.value, 'cons_noisegen', '1');
    _check(
      _codec.lookupFunction<
            Int32 Function(_Handle, _Handle, _Handle),
            int Function(_Handle, _Handle, _Handle)
          >('avcodec_open2')(_context.value, codec, nullptr) >=
          0,
    );
    final input = switch (channels) {
      1 => 'mono',
      2 => 'stereo',
      6 => '5.1(side)',
      _ => throw const FormatException(),
    };
    for (final side in ['in', 'out']) {
      option(_swr.value, '${side}_chlayout', side == 'in' ? input : 'stereo');
      option(_swr.value, '${side}_sample_rate', '$rate');
      option(_swr.value, '${side}_sample_fmt', side == 'in' ? 'fltp' : 's16');
    }
    _check(
      _resample.lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(
            'swr_init',
          )(_swr.value) >=
          0,
    );
  });

  void decode(Uint8List input, Uint8List? output, int offset) {
    _check(
      !_closed &&
          input.length >= 7 &&
          input.length <= 3840 &&
          ac3Layout(input, enhanced: enhanced) ==
              (rate: rate, channels: channels),
    );
    final packet = _packet.value;
    _check(_new(packet, input.length) == 0);
    try {
      packet
          .cast<_Packet>()
          .ref
          .data
          .asTypedList(input.length)
          .setAll(0, input);
      _check(_send(_context.value, packet) == 0);
    } finally {
      _unref(packet);
    }
    _check(_receive(_context.value, _frame.value) == 0);
    final f = _frame.value.cast<_Frame>().ref;
    _check(
      f.samples == samples &&
          f.format == 8 &&
          f.planes != nullptr &&
          f.data[channels] == nullptr,
    );
    for (var i = 0; i < channels; i++) {
      _check(f.data[i] != nullptr);
    }
    if (output == null) return;
    _check(_convert(_swr.value, _out, samples, f.planes, samples) == samples);
    output.setRange(offset, offset + bytes, _out.value.asTypedList(bytes));
  }

  bool _closed = false;
  void close() {
    if (_closed) return;
    _closed = true;
    _codec.lookupFunction<_Free, void Function(Pointer<_Handle>)>(
      'avcodec_free_context',
    )(_context);
    _codec.lookupFunction<_Free, void Function(Pointer<_Handle>)>(
      'av_packet_free',
    )(_packet);
    _util.lookupFunction<_Free, void Function(Pointer<_Handle>)>(
      'av_frame_free',
    )(_frame);
    _resample.lookupFunction<_Free, void Function(Pointer<_Handle>)>(
      'swr_free',
    )(_swr);
    if (_out.value != nullptr) calloc.free(_out.value);
    for (final p in [_out, _swr, _packet, _frame, _context]) {
      calloc.free(p);
    }
  }
}
