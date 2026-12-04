// Behaviour of the JavaScript environment a runtime sets up: timers, the
// sendMessage channel, promises and value conversion.
// Runs on the host engine (JavaScriptCore on macOS). Issue numbers refer to
// https://github.com/abner/flutter_js/issues.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_js_runtime/flutter_js.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late JavascriptRuntime runtime;

  setUp(() => runtime = getJavascriptRuntime(xhr: false));
  tearDown(() => runtime.dispose());

  group('setTimeout', () {
    test('fires for delays that are not integers (#62)', () async {
      runtime.evaluate('''globalThis.fired = [];
        setTimeout(function () { fired.push('integer'); }, 10);
        setTimeout(function () { fired.push('fraction'); }, 10.5);
        setTimeout(function () { fired.push('string'); }, "10");
        setTimeout(function () { fired.push('missing'); });
        setTimeout(function () { fired.push('NaN'); }, NaN);
        setTimeout(function () { fired.push('negative'); }, -5);
        setTimeout(function () { fired.push('text'); }, "soon");
        setTimeout(function () { fired.push('array'); }, [10]);''');
      await Future.delayed(const Duration(milliseconds: 300));
      expect(
          runtime.evaluate('fired.sort().join()').stringResult,
          'NaN,array,fraction,integer,missing,negative,string,text');
    });

    test('a fractional delay is truncated, not treated as 0', () async {
      runtime.evaluate('''globalThis.late = false;
        setTimeout(function () { late = true; }, 400.9);''');
      await Future.delayed(const Duration(milliseconds: 100));
      expect(runtime.evaluate('String(late)').stringResult, 'false');
      await Future.delayed(const Duration(milliseconds: 500));
      expect(runtime.evaluate('String(late)').stringResult, 'true');
    });
  });

  group('sendMessage from JavaScript', () {
    // Wraps the call so the outcome is a string on every engine.
    String call(String js) => runtime.evaluate('''(function () {
      try { return 'returned:' + String($js); }
      catch (e) { return 'threw'; } })()''').stringResult;

    test('with fewer than two arguments throws instead of crashing', () {
      runtime.onMessage('channel', (args) => 'reply');
      expect(call("sendMessage('channel', '1')"), 'returned:reply');
      expect(call("sendMessage('channel')"), 'threw');
      expect(call('sendMessage()'), 'threw');
      // The runtime is still usable.
      expect(call("sendMessage('channel', '2')"), 'returned:reply');
    });

    test('an async handler that fails rejects the promise', () async {
      runtime.onMessage(
          'fail', (args) => Future<String>.error('bad "quote"\nsecond line'));
      runtime.evaluate('''globalThis.outcome = 'pending';
        Promise.resolve(sendMessage('fail', '1')).then(
          function () { outcome = 'resolved'; },
          function () { outcome = 'rejected'; });''');
      for (var i = 0; i < 50; i++) {
        await Future.delayed(const Duration(milliseconds: 20));
        runtime.executePendingJob();
        if (runtime.evaluate('outcome').stringResult != 'pending') break;
      }
      expect(runtime.evaluate('outcome').stringResult, 'rejected');
    });
  });

  group('throwing a value that is not an Error', () {
    for (final (script, text) in [
      ('throw 1', '1'),
      ('throw "plain text"', 'plain text'),
      ('throw false', 'false'),
      ('throw null', 'null'),
      ('throw undefined', 'undefined'),
    ]) {
      test('$script is reported as an error', () {
        final result = runtime.evaluate(script);
        expect(result.isError, isTrue);
        expect(result.stringResult, contains(text));
        expect(runtime.evaluate('1 + 1').stringResult, '2');
      });
    }

    test('callFunction throws', () {
      final fn = runtime.evaluate('(function () { throw "plain text"; })');
      final arg = runtime.evaluate('1');
      expect(
        () => runtime.callFunction(fn.rawResult, arg.rawResult),
        throwsA(isA<Exception>().having(
            (e) => '$e', 'message', contains('plain text'))),
      );
    }, skip: !Platform.isMacOS); // not implemented on QuickJS
  });

  group('timers', () {
    Future<void> wait(int ms) => Future.delayed(Duration(milliseconds: ms));
    String eval(String js) => runtime.evaluate(js).stringResult;

    test('return positive, distinct ids', () {
      expect(
          eval('''[setTimeout(function () {}, 5), setInterval(function () {}, 5)]
              .every(function (id) { return Number.isInteger(id) && id > 0; })
              && setTimeout(function () {}) !== setTimeout(function () {})'''),
          'true');
    });

    test('a cleared timeout or interval does not fire', () async {
      runtime.evaluate('''globalThis.fired = [];
        clearTimeout(setTimeout(function () { fired.push('a'); }, 10));
        clearInterval(setTimeout(function () { fired.push('b'); }, 10));
        clearTimeout(setInterval(function () { fired.push('c'); }, 10));
        clearInterval(String(setInterval(function () { fired.push('d'); }, 10)));
        setTimeout(function () { fired.push('kept'); }, 10);''');
      await wait(100);
      expect(eval('fired.join()'), 'kept');
    });

    test('unknown ids are ignored', () async {
      for (final id in ['', '0', '-1', '999', 'null', 'undefined', 'NaN',
          '"x"', '"toString"', '({})', 'Symbol()']) {
        expect(runtime.evaluate('clearTimeout($id)').isError, isFalse,
            reason: id);
        expect(runtime.evaluate('clearInterval($id)').isError, isFalse,
            reason: id);
      }
    });

    test('an interval repeats until it is cleared, also by itself', () async {
      runtime.evaluate('''globalThis.count = 0;
        var id = setInterval(function () { if (++count === 3) clearInterval(id); }, 10);''');
      await wait(200);
      expect(eval('count'), '3');
    });

    test('an interval with delay 0 leaves the event loop free', () async {
      runtime.evaluate('''globalThis.count = 0;
        setInterval(function () { count++; });''');
      await wait(100);
      expect(int.parse(eval('count')), inInclusiveRange(2, 26));
    });

    test('extra arguments reach the callback', () async {
      runtime.evaluate('''globalThis.got = [];
        setTimeout(function () { got.push([].slice.call(arguments)); }, 5, 'a', {b: 1});
        var id = setInterval(function (x) { got.push(x); clearInterval(id); }, 30, 'i');''');
      await wait(150);
      expect(eval('JSON.stringify(got)'), '[["a",{"b":1}],"i"]');
    });

    test('a script may define clearTimeout itself', () {
      for (final script in [
        'const clearTimeout = function () { return "own"; };',
        'function clearInterval() { return "own"; }',
      ]) {
        expect(runtime.evaluate(script).isError, isFalse, reason: script);
      }
      expect(eval('clearTimeout() + clearInterval()'), 'ownown');
    });

    test('an error in a callback is printed; intervals go on', () async {
      final printed = <String>[];
      await runZoned(() async {
        runtime.evaluate('''globalThis.count = 0;
          setTimeout(function () { throw new Error('from timeout'); }, 5);
          setInterval(function () { count++; throw new Error('from interval'); }, 20);''');
        await wait(150);
      }, zoneSpecification: ZoneSpecification(
          print: (_, __, ___, line) => printed.add(line)));
      expect(printed.where((l) => l.contains('from timeout')), hasLength(1));
      expect(int.parse(eval('count')), greaterThan(1));
      expect(printed.where((l) => l.contains('from interval')),
          hasLength(greaterThan(1)));
    });
  });

  group('console', () {
    List<String> printedBy(String js) {
      final printed = <String>[];
      runZoned(() => expect(runtime.evaluate(js).isError, isFalse, reason: js),
          zoneSpecification: ZoneSpecification(
              print: (_, __, ___, line) => printed.add(line)));
      return printed;
    }

    test('every level prints its arguments', () {
      for (final level in ['log', 'info', 'debug', 'warn', 'error']) {
        expect(printedBy("console.$level('a', 1, {b: [true]}, null)"),
            ['a 1 {b: [true]} null']);
      }
    });

    test('an Error prints its text and its own properties', () {
      final plain = printedBy('console.log("x", new TypeError("bad"), 1)');
      expect(plain.join('\n'), allOf(startsWith('x TypeError: bad'), endsWith(' 1')));
      expect(plain.join('\n'), isNot(contains('{}')));
      final extra = printedBy(
          'console.error(Object.assign(new Error("boom"), {code: 42}))');
      expect(extra.join('\n'),
          allOf(startsWith('Error: boom'), endsWith('{code: 42}')));
    });

    test('values JSON cannot represent do not throw', () {
      expect(
          printedBy('''var shared = {n: 1};
            var o = {a: shared, b: shared}; o.self = o;
            console.log('x', undefined, o)'''),
          ['x null {a: {n: 1}, b: {n: 1}, self: [Circular]}']);
      expect(printedBy('console.log(BigInt(5))'), ['5']);
      expect(
          printedBy('console.log({get a() { throw new Error("getter"); }})'),
          ['[object Object]']);
    });
  });

  group('async onMessage handler', () {
    Future<void> settle() => Future.delayed(const Duration(milliseconds: 100));

    test('returning the same Future to several calls answers each', () async {
      final answer = Completer<String>();
      runtime.onMessage('cached', (args) => answer.future);
      runtime.evaluate('''globalThis.got = [];
        for (let i = 1; i <= 3; i++) {
          sendMessage('cached', '1').then(function (v) { got.push(v + i); });
        }''');
      answer.complete('a');
      await settle();
      runtime.evaluate(
          "sendMessage('cached', '1').then(function (v) { got.push(v + 4); });");
      await settle();
      expect(runtime.evaluate('got.join()').stringResult, 'a1,a2,a3,a4');
    });

    test('leaves no globals behind', () async {
      runtime.onMessage('ok', (args) async => 1);
      runtime.onMessage('bad', (args) async => throw StateError('no'));
      runtime.onMessage('odd', (args) async => Object()); // not JSON
      int globals() => int.parse(runtime
          .evaluate('Object.getOwnPropertyNames(globalThis).length')
          .stringResult);
      final before = globals();
      runtime.evaluate('''['ok', 'bad', 'odd'].forEach(function (c) {
        for (let i = 0; i < 10; i++) {
          sendMessage(c, '1').catch(function () {});
        }
      });''');
      await settle();
      expect(globals(), before);
    });
  });

  test('an error in an onMessage handler is thrown in JavaScript', () {
    runtime.onMessage('fail', (args) => throw StateError('from Dart'));
    expect(
        runtime.evaluate('''(function () {
          try { sendMessage('fail', '1'); return 'returned'; }
          catch (e) { return String(e.message); } })()''').stringResult,
        contains('from Dart'));
    final uncaught = runtime.evaluate("sendMessage('fail', '1')");
    expect(uncaught.isError, isTrue);
    expect(uncaught.stringResult, contains('from Dart'));
  });

  test('a result that starts with "ERROR:" is not an error', () {
    final result = runtime.evaluate('"ERROR: just text"');
    expect(result.isError, isFalse);
    expect(result.stringResult, 'ERROR: just text');
  });

  test('a thrown object is described by its content', () {
    final thrown = runtime.evaluate('throw {code: 42}');
    expect(thrown.isError, isTrue);
    expect(thrown.stringResult, allOf(contains('code'), contains('42')));
    expect(runtime.evaluate('throw new Error("boom")').stringResult,
        contains('boom'));
    expect(
        runtime.evaluate('var c = {}; c.c = c; throw c').stringResult,
        isNot(contains('undefined')));
  });

  test('Dart sendMessage passes special characters to JavaScript', () {
    final received = <dynamic>[];
    runtime.onMessage('received', (args) => received.add(args));
    runtime.evaluate('''
      globalThis.DART_TO_QUICKJS_CHANNEL_sendMessage = function () {
        sendMessage('received', JSON.stringify(Array.from(arguments)));
      };''');
    const args = ["it's", 'a "quote"', r'back\slash', 'two\nlines', '\u2028'];
    runtime.sendMessage(channelName: "chan'nel", args: args);
    runtime.sendMessage(channelName: 'c', args: args, uuid: "id'1");
    expect(received, [
      ["chan'nel", jsonEncode(args)],
      ['c', jsonEncode(args), "id'1"],
    ]);
  });

  test('handlePromise does not touch a global named idx', () async {
    runtime.evaluate('var idx = "mine";');
    final promise = runtime.evaluate('Promise.resolve(7)');
    runtime.executePendingJob();
    final result = await runtime.handlePromise(promise,
        timeout: const Duration(seconds: 3));
    expect(result.stringResult, '7');
    expect(runtime.evaluate('idx').stringResult, 'mine');
  });

  test('evaluate does not leak memory on every call', () async {
    const script = 'Math.max(1, 2) + JSON.stringify({a: 1}).length';
    // Evaluates in batches, returning to the event loop in between as an
    // app does.
    Future<void> evaluateBatches(int batches) async {
      for (var batch = 0; batch < batches; batch++) {
        for (var i = 0; i < 5000; i++) {
          runtime.evaluate(script);
        }
        await Future<void>.delayed(Duration.zero);
      }
    }

    // Let the engine's own caches and heap settle first.
    await evaluateBatches(4);
    final before = ProcessInfo.currentRss;
    await evaluateBatches(120); // 600,000 evaluates
    final grownMb = (ProcessInfo.currentRss - before) / (1024 * 1024);
    // The old leaks grew about 190 MB (JavaScriptCore) and 24 MB (QuickJS)
    // here; without them growth stays within a few MB.
    expect(grownMb, lessThan(12));
  }, retry: 2); // the process's memory use sometimes jumps on its own

  // Object results are checked for then/catch and errors read message/stack;
  // each property read leaked its name (JavaScriptCore).
  // Measured over 200,000 evaluates: an object grew 40 MB before the fix and
  // under 1 MB after; an error 121 MB before and about 23 MB after.
  for (final entry in {
    'an object': ('({a: 1})', 12),
    'an error': ('throw new Error("boom")', 60),
  }.entries) {
    final (script, limitMb) = entry.value;
    test('evaluate returning ${entry.key} does not leak memory', () async {
      Future<void> evaluateBatches(int batches) async {
        for (var batch = 0; batch < batches; batch++) {
          for (var i = 0; i < 5000; i++) {
            runtime.evaluate(script);
          }
          await Future<void>.delayed(Duration.zero);
        }
      }

      await evaluateBatches(4);
      final before = ProcessInfo.currentRss;
      await evaluateBatches(40); // 200,000 evaluates
      final grownMb = (ProcessInfo.currentRss - before) / (1024 * 1024);
      expect(grownMb, lessThan(limitMb));
    });
  }

  group('convertValue', () {
    T? convert<T>(String js) => runtime.convertValue<T>(runtime.evaluate(js));

    test('a function or a circular object does not throw', () {
      expect(() => convert<dynamic>('(function () {})'), returnsNormally);
      expect(() => convert<dynamic>('var o = {}; o.o = o; o'), returnsNormally);
    });

    test('an object does not leak memory', () async {
      runtime.evaluate('var text = {t: "x".repeat(1000)};');
      Future<void> convertBatches(int batches) async {
        for (var batch = 0; batch < batches; batch++) {
          for (var i = 0; i < 1000; i++) {
            convert<dynamic>('text');
          }
          await Future<void>.delayed(Duration.zero);
        }
      }

      await convertBatches(10);
      final before = ProcessInfo.currentRss;
      await convertBatches(60); // 60,000 conversions of 1 KB
      final grownMb = (ProcessInfo.currentRss - before) / (1024 * 1024);
      expect(grownMb, lessThan(25));
    });

    test('whole numbers are int, others double', () {
      expect(convert<num>('5'), 5);
      expect(convert<num>('5'), isA<int>());
      expect(convert<num>('2 ** 40'), 1099511627776);
      expect(convert<num>('1.5'), 1.5);
      expect(convert<num>('1e-7'), 1e-7);
    });

    test('NaN, Infinity and numbers beyond int64 are double', () {
      expect(convert<num>('0 / 0'), isNaN);
      expect(convert<num>('1 / 0'), double.infinity);
      expect(convert<num>('-1 / 0'), double.negativeInfinity);
      expect(convert<num>('1e21'), 1e21);
      expect(convert<num>('1e21'), isA<double>());
      expect(convert<num>('-(2 ** 63)'), isA<double>());
    });

    test('whole numbers up to the int64 limit are int', () {
      expect(convert<num>('9.21e18'), 9210000000000000000);
      expect(convert<num>('9.21e18'), isA<int>());
      expect(convert<num>('-9.21e18'), isA<int>());
    });

    test('a number that does not fit the requested type gives null', () {
      expect(convert<int>('1.5'), isNull);
      expect(convert<int>('0 / 0'), isNull);
    });
  });
}
