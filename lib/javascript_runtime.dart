import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:flutter/foundation.dart';

import 'js_eval_result.dart';
import 'src/runtime_lifecycle.dart';

class FlutterJsPlatformEmpty extends JavascriptRuntime {
  @override
  JsEvalResult callFunction(Pointer<NativeType> fn, Pointer<NativeType> obj) {
    throw UnimplementedError();
  }

  @override
  T? convertValue<T>(JsEvalResult jsValue) {
    throw UnimplementedError();
  }

  @override
  void dispose() {}

  @override
  JsEvalResult evaluate(String code, {String? sourceUrl}) {
    throw UnimplementedError();
  }

  @override
  Future<JsEvalResult> evaluateAsync(String code, {String? sourceUrl}) {
    throw UnimplementedError();
  }

  @override
  int executePendingJob() {
    throw UnimplementedError();
  }

  @override
  String getEngineInstanceId() {
    throw UnimplementedError();
  }

  @override
  void initChannelFunctions() {
    throw UnimplementedError();
  }

  @override
  String jsonStringify(JsEvalResult jsValue) {
    throw UnimplementedError();
  }

  @override
  bool setupBridge(String channelName, void Function(dynamic args) fn) {
    throw UnimplementedError();
  }

  @override
  void setInspectable(bool inspectable) {
    throw UnimplementedError();
  }
}

abstract class JavascriptRuntime {
  static bool debugEnabled = false;

  @protected
  JavascriptRuntime init() {
    initChannelFunctions();
    _setupConsoleLog();
    _setupSetTimeout();
    return this;
  }

  Map<String, dynamic> localContext = {};

  Map<String, dynamic> dartContext = {};

  void dispose();

  static Map<String, Map<String, Function(dynamic arg)>>
      _channelFunctionsRegistered = {};

  static Map<String, Map<String, Function(dynamic arg)>>
      get channelFunctionsRegistered => _channelFunctionsRegistered;

  JsEvalResult evaluate(String code, {String? sourceUrl});

  Future<JsEvalResult> evaluateAsync(String code, {String? sourceUrl});

  JsEvalResult callFunction(Pointer fn, Pointer obj);

  T? convertValue<T>(JsEvalResult jsValue);

  String jsonStringify(JsEvalResult jsValue);

  @protected
  void initChannelFunctions();

  int executePendingJob();

  void _setupConsoleLog() {
    evaluate("""
    var console = (function () {
      // For values JSON.stringify rejects: circular references and BigInt.
      function toSafeValue(value) {
        var parents = [];
        try {
          var json = JSON.stringify(value, function (key, item) {
            if (typeof item === 'bigint') return String(item);
            if (typeof item !== 'object' || item === null) return item;
            while (parents.length && parents[parents.length - 1] !== this) {
              parents.pop();
            }
            if (parents.indexOf(item) !== -1) return '[Circular]';
            parents.push(item);
            return item;
          });
          return json && JSON.parse(json);
        } catch (e) {
          return Object.prototype.toString.call(value);
        }
      }
      // JSON has no text for an Error, only for properties added to it.
      function withErrorText(value) {
        if (!(value instanceof Error)) return [value];
        var text = (String(value) + '\\n' + (value.stack || '')).trim();
        return Object.keys(value).length ? [text, value] : [text];
      }
      function printer(level) {
        return function () {
          var values = [level].concat(...Array.from(arguments, withErrorText));
          var message;
          try {
            message = JSON.stringify(values);
          } catch (e) {
            message = JSON.stringify(values.map(toSafeValue));
          }
          sendMessage('ConsoleLog', message);
        };
      }
      return {
        log: printer('log'),
        info: printer('info'),
        debug: printer('debug'),
        warn: printer('info'),
        error: printer('error')
      };
    })();""");
    onMessage('ConsoleLog', (dynamic args) {
      args..removeAt(0);
      String output = args.join(' ');
      print(output);
    });
  }

  void _setupSetTimeout() {
    // The functions are assigned, not declared, so that a script can still
    // declare its own (`const clearTimeout = ...`).
    evaluate("""
      var __NATIVE_FLUTTER_JS__setTimeoutCount = 0;
      var __NATIVE_FLUTTER_JS__setTimeoutCallbacks = Object.create(null);
      (function (callbacks) {
        function schedule(id, delay) {
          sendMessage('SetTimeout', JSON.stringify({ timeoutIndex: String(id), timeout: delay }));
        }
        function start(callback, delay, args, repeat) {
          delay = Number(delay);
          // Keeps an interval without a delay from blocking the event loop.
          if (repeat && !(delay >= 4 && delay < Infinity)) delay = 4;
          var id = ++__NATIVE_FLUTTER_JS__setTimeoutCount;
          callbacks[id] = function () {
            if (!repeat) delete callbacks[id];
            try {
              callback.apply(globalThis, args);
            } finally {
              if (repeat && callbacks[id]) schedule(id, delay);
            }
          };
          schedule(id, delay);
          return id;
        }
        function clear(id) {
          if (!callbacks[id]) return;
          delete callbacks[id];
          sendMessage('SetTimeout', JSON.stringify({ timeoutIndex: String(id), clear: true }));
        }
        globalThis.setTimeout = function setTimeout(callback, delay, ...args) {
          return start(callback, delay, args, false);
        };
        globalThis.setInterval = function setInterval(callback, delay, ...args) {
          return start(callback, delay, args, true);
        };
        globalThis.clearTimeout = function clearTimeout(id) { clear(id); };
        globalThis.clearInterval = function clearInterval(id) { clear(id); };
      })(__NATIVE_FLUTTER_JS__setTimeoutCallbacks);
      1
    """);
    onMessage('SetTimeout', (dynamic args) {
      try {
        final String idx = args['timeoutIndex'];
        if (args['clear'] == true) {
          cancelRuntimeTimer(this, idx);
          return;
        }
        // As in browsers: the delay is converted to a number and truncated;
        // anything that is not a finite number counts as 0.
        final rawDelay = args['timeout'];
        final num delay = rawDelay is num
            ? rawDelay
            : rawDelay is String
                ? (num.tryParse(rawDelay.trim()) ?? 0)
                : rawDelay == true
                    ? 1
                    : 0;
        int duration = delay.isFinite ? delay.toInt() : 0;

        // Owned by the runtime, so dispose() cancels it.
        ownRuntimeTimer(
          this,
          Timer(Duration(milliseconds: duration), () {
            releaseRuntimeTimer(this, idx);
            if (isRuntimeDisposed(this)) return;
            // Promise callbacks that are already due run before the timer's.
            executePendingJob();
            if (isRuntimeDisposed(this)) return;
            final result = evaluate("""
              if (__NATIVE_FLUTTER_JS__setTimeoutCallbacks[$idx]) {
                __NATIVE_FLUTTER_JS__setTimeoutCallbacks[$idx]();
              }
            """);
            if (result.isError) print('Uncaught ${result.stringResult}');
          }),
          key: idx,
        );
      } on Exception catch (e) {
        print('Exception no setTimeout: $e');
      } on Error catch (e) {
        print('Erro no setTimeout: $e');
      }
    });
  }

  sendMessage({
    required String channelName,
    required List<String> args,
    String? uuid,
  }) {
    // Each argument is passed as a JavaScript string literal.
    final literals = [channelName, jsonEncode(args), if (uuid != null) uuid]
        .map(jsonEncode)
        .join(', ');
    evaluate('DART_TO_QUICKJS_CHANNEL_sendMessage($literals);');
  }

  onMessage(String channelName, dynamic Function(dynamic args) fn) {
    setupBridge(channelName, fn);
  }

  bool setupBridge(String channelName, void Function(dynamic args) fn);

  String getEngineInstanceId();

  void setInspectable(bool inspectable);
}
