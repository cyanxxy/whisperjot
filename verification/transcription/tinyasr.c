// Copyright 2026 Mansour Damanpak. Licensed under Apache-2.0.
// tinyasr.h, ffi.rs and file.rs at c2e03f2, checked 2026-12-30.
#include "tinyasr.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void check(int ok, const char *what) {
    if (!ok) {
        fprintf(stderr, "TinyASR check failed: %s\n", what);
        exit(EXIT_FAILURE);
    }
}

static void drain_silence(tinyasr_file *file) {
    // NULL asks for more samples or marks EOF. An empty piece isn't EOF.
    const char *piece;
    int count = 0;
    while ((piece = tinyasr_file_next(file)) != NULL) {
        check(++count <= 26, "drain did not terminate within the number of frames");
        check(strcmp(piece, "[]") == 0, "silence produced words");
    }
}

static void probe(const char *pack, const char **languages, unsigned count) {
    char error[512] = {0};
    tinyasr_models *model = tinyasr_load_file(pack, "silero_vad.onnx", error, sizeof error);
    check(model != NULL, error);
    check(tinyasr_lang_count(model) == count, "language count");
    const char *invalid[] = {NULL, "", "en,ru", "zz"};
    for (unsigned i = 0; i < sizeof invalid / sizeof *invalid; ++i) {
        error[0] = 0;
        check(tinyasr_file_new(model, invalid[i], 0, error, sizeof error) == NULL && error[0],
              "expected a language error");
    }
    for (unsigned i = 0; i < count; ++i) {
        const char *code = tinyasr_lang(model, i);
        check(code && !strcmp(code, languages[i]), "unexpected language code");
        tinyasr_file *file = tinyasr_file_new(model, languages[i], 0, error, sizeof error);
        check(file != NULL, error);
        const char *selected = tinyasr_file_lang(file);
        check(selected && !strcmp(selected, languages[i]), "wrong language selected");

        // One second plus a single sample forces a partial 40 ms frame at EOF.
        const float silence[16000] = {0};
        tinyasr_file_push(file, silence, 16000);
        drain_silence(file);
        check(tinyasr_file_position(file) == 1.0f, "first second was not consumed");
        tinyasr_file_push(file, silence, 1);
        drain_silence(file);
        tinyasr_file_finish(file);
        drain_silence(file);
        // The duration rounds up to 26 frames. The last silent frame does
        // not advance the decode position. Waiting for 100% would hang.
        const float progress = tinyasr_file_progress(file);
        check(progress > 0.9615f && progress < 0.9616f, "expected 25/26 progress at EOF");
        tinyasr_file_free(file);
        printf("PASS %s %s, 16001 silent samples\n", pack, languages[i]);
    }
    tinyasr_free(model);
}

static void emit_words(tinyasr_file *file) {
    const char *piece;
    while ((piece = tinyasr_file_next(file)) != NULL) puts(piece);
}

static void transcribe_fixture(void) {
    char error[512] = {0};
    tinyasr_models *model = tinyasr_load_file("en-ru-uk.tzf", "silero_vad.onnx", error, sizeof error);
    check(model != NULL, error);
    tinyasr_file *file = tinyasr_file_new(model, "en", 4, error, sizeof error);
    check(file != NULL, error);
    float block[16000];
    for (int second = 0; second < 600; ++second) {
        check(fread(block, sizeof *block, 16000, stdin) == 16000, "short input");
        tinyasr_file_push(file, block, 16000);
        emit_words(file);
    }
    check(getchar() == EOF && !ferror(stdin), "unexpected input");
    puts("finish");
    tinyasr_file_finish(file);
    emit_words(file);
    tinyasr_file_free(file);
    tinyasr_free(model);
}

int main(int argc, char **argv) {
    check(tinyasr_version() == 10, "C API version");
    if (argc == 2 && !strcmp(argv[1], "--speech")) {
        transcribe_fixture();
        return 0;
    }
    const char *trilingual[] = {"en", "ru", "uk"};
    const char *persian[] = {"fa"};
    probe("en-ru-uk.tzf", trilingual, 3);
    probe("fa.tzf", persian, 1);
    return 0;
}
