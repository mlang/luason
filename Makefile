CFLAGS += -Iinclude
CFLAGS += $(shell pkg-config --cflags lua)
CFLAGS += -O3

MODULES=luason/audio/miniaudio.so luason/dsp/core.so luason/jit/gccjit.so luason/ui/loop.so

all: $(MODULES)

clean:
	rm -f $(MODULES)

luason/audio/miniaudio.so: miniaudio.c
	$(CC) $(CFLAGS) -shared -o $@ $<

luason/dsp/core.so: dsp.c
	$(CC) $(CFLAGS) -shared -o $@ $< -lsndfile

luason/jit/gccjit.so: gccjit.c
	$(CC) $(CFLAGS) -shared -o $@ $< -lgccjit

luason/ui/loop.so: loop.c
	$(CC) -fPIC $(CFLAGS) -shared -o $@ $< -lncursesw
