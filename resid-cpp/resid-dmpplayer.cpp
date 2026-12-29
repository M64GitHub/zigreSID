// resid-dmpplayer.cpp, 2023 M64

#include "resid-dmpplayer.h"
#include "resid-dmpplayer-ctx.h"
#include <string.h>

static const unsigned int NUM_REGS = 25;
static const unsigned int HEADER_SIZE = 32; // timed and write dumps
static const unsigned int TIMED_FRAME_SIZE = 32;
static const unsigned int WRITE_ENTRY_SIZE = 4;
static const double PAL_CLOCK = 985248;

static unsigned int read_u32(const unsigned char *p)
{
    return p[0] | (p[1] << 8) | (p[2] << 16) | ((unsigned int)p[3] << 24);
}

ReSIDDmpPlayer::ReSIDDmpPlayer(ReSID *r)
    : R(r), dmp(0), dmp_idx(0), dmp_len(0), samples2do(0), samples_rest(0),
      frame_size(NUM_REGS), timed_clock(0), write_clock(0), write_pos()
{
    D = new DmpPlayerContext();

    D->buf_ptr_playing = 0;
    D->buf_ptr_next = 0;
    D->updates_external = false;
    D->buf_consumed = false;
    D->buf_lock = false;
    D->stat_cnt = 0;
    D->stat_bufwrites = 0;
    D->stat_framectr = 0;
    D->stat_buf_underruns = 0;
}

ReSIDDmpPlayer::~ReSIDDmpPlayer()
{
    delete D;
}

void ReSIDDmpPlayer::SetDmp(unsigned char *dump, unsigned int len)
{
    dmp = dump;
    dmp_len = len;
    frame_size = NUM_REGS;
    timed_clock = 0;
    write_pos = WritePos();
    if (write_clock) R->SetClockRate(PAL_CLOCK); // the one before was exact
    write_clock = 0;

    if (!dump || len < HEADER_SIZE || read_u32(dump + 8) == 0) return;

    if (!memcmp(dump, "SIDT\x01", 5)) {
        timed_clock = read_u32(dump + 8);
        frame_size = TIMED_FRAME_SIZE;
    } else if (!memcmp(dump, "SIDW\x01", 5)) {
        write_clock = read_u32(dump + 8);
        R->SetClockRate(write_clock);
    } else {
        return;
    }
    dmp += HEADER_SIZE;
    dmp_len -= HEADER_SIZE;
}

// returns true at the end of the dump, the buffer is always filled
bool ReSIDDmpPlayer::render_writes(WritePos &pos, short *buffer, int samples)
{
    int done = 0;

    while (done < samples) {
        if (pos.cycles == 0) {
            if (pos.pending && pos.pending[2] < NUM_REGS)
                R->WriteReg(pos.pending[2], pos.pending[3]);
            pos.pending = 0;

            if (pos.idx + WRITE_ENTRY_SIZE > dmp_len) {
                clock_samples(samples - done, buffer + done);
                return true;
            }
            pos.pending = dmp + pos.idx;
            pos.cycles = pos.pending[0] | (pos.pending[1] << 8);
            pos.idx += WRITE_ENTRY_SIZE;
            continue;
        }
        done += R->ClockPart(pos.cycles, buffer + done, samples - done);
    }
    return false;
}

int ReSIDDmpPlayer::frame_samples(const unsigned char *frame, double *rest)
{
    if (!timed_clock) return R->SAMPLES_PER_FRAME;

    double samples =
        (double)read_u32(frame + 28) * R->GetSamplingRate() / timed_clock +
        *rest;
    int whole = (int)samples;
    *rest = samples - whole;
    return whole;
}

// Clock() stops when it has all samples: give it more cycles than it needs.
// The exact number, rounded, would now and then be one sample short.
void ReSIDDmpPlayer::clock_samples(int samples, short *buffer)
{
    if (samples <= 0) return;
    R->Clock((unsigned int)((samples + 1) * (R->CYCLES_PER_SAMPLE + 1.0)),
             buffer, samples);
}

DmpPlayerContext *ReSIDDmpPlayer::GetPlayerContext() const
{
    return D;
}

DP_PLAYSTATE ReSIDDmpPlayer::GetPlayerStatus()
{
    return D->play_state;
}

void ReSIDDmpPlayer::Play()
{
    if (!dmp || !dmp_len) return;

    D->buf_ptr_playing = 0;
    D->buf_ptr_next = D->buf1;
    if (!write_clock) set_next_regs();
    FillAudioBuffer();
    D->buf_lock = false;

    // start audio playback
    D->play_state = PLAYER_PLAYING;
}

void ReSIDDmpPlayer::Stop()
{
    D->play_state = PLAYER_STOPPED;
    dmp_idx = 0;
    write_pos = WritePos();
}

void ReSIDDmpPlayer::Pause()
{
    D->play_state = PLAYER_PAUSED;
}

void ReSIDDmpPlayer::Continue()
{
    D->play_state = PLAYER_PLAYING;
}

void ReSIDDmpPlayer::Reset()
{
    // Reset dump index to beginning
    dmp_idx = 0;
    write_pos = WritePos();

    // Reset buffer state
    D->buf_ptr_playing = 0;
    D->buf_ptr_next = D->buf1;
    D->buf_consumed = false;
    D->buf_calculated = false;
    D->buf_lock = false;

    // Refill first buffer with data from beginning
    if (!write_clock) set_next_regs();
    FillAudioBuffer();
}

bool ReSIDDmpPlayer::IsPlaying()
{
    if (D->play_state == PLAYER_PLAYING) return true;
    return false;
}

void ReSIDDmpPlayer::UpdateExternal(bool b)
{
    D->updates_external = b;
}

int ReSIDDmpPlayer::set_next_regs()
{
    if (!dmp || !dmp_len) return 2;
    if (dmp_idx == 0) samples_rest = 0;
    if ((dmp_idx + frame_size) > dmp_len) {
        samples2do = R->SAMPLES_PER_FRAME;
        return 1;
    }

    R->WriteRegs(dmp + dmp_idx, NUM_REGS);
    samples2do = frame_samples(dmp + dmp_idx, &samples_rest);
    dmp_idx += frame_size;

    return 0;
}

bool ReSIDDmpPlayer::FillAudioBuffer()
{
    int bufpos = 0;
    int remainder = 0;

    D->buf_lock = true;

    if (write_clock) {
        bool end = render_writes(write_pos, D->buf_ptr_next,
                                 CFG_AUDIO_BUF_SIZE);
        D->stat_framectr = write_pos.idx / WRITE_ENTRY_SIZE;
        D->buf_lock = false;
        return end;
    }

    while ((bufpos + samples2do) < CFG_AUDIO_BUF_SIZE) {
        clock_samples(samples2do, D->buf_ptr_next + bufpos);
        bufpos += samples2do;
        D->stat_framectr++;
        if (set_next_regs()) return true; // end of dmp reached
    }

    remainder = CFG_AUDIO_BUF_SIZE - bufpos;
    clock_samples(remainder, D->buf_ptr_next + bufpos);
    samples2do -= remainder;
    bufpos = 0;

    D->buf_lock = false;
    return false;
}

unsigned int ReSIDDmpPlayer::RenderAudio(unsigned int start_step,
                                         unsigned int num_steps,
                                         unsigned int buf_size, short *buffer)
{
    unsigned int steps_done = 0;
    unsigned int my_dmp_idx = 0;
    unsigned long bufpos = 0;
    unsigned long remainder = 0;
    int l_samples2do = R->SAMPLES_PER_FRAME;
    double l_rest = 0;

    memset(buffer, 0, buf_size);

    if (!dmp || !dmp_len) return 0;
    if (write_clock) {
        WritePos pos = WritePos();
        render_writes(pos, buffer, buf_size);
        return pos.idx / WRITE_ENTRY_SIZE;
    }
    if ((frame_size * (start_step + num_steps)) > dmp_len) return 0;

    // skip to start_pos
    for (int i = 0; i < ((int)start_step - 1); i++) {
        if ((my_dmp_idx + frame_size) > dmp_len) return 0;
        my_dmp_idx += frame_size;
    }

    bool end_reached = false;
    while (((bufpos + l_samples2do) < buf_size) &&
           steps_done < (num_steps - 1)) {
        clock_samples(l_samples2do, buffer + bufpos);
        bufpos += l_samples2do;
        if (my_dmp_idx + frame_size > dmp_len) {
            end_reached = true;
            break;
        }; // end of dmp reached
        R->WriteRegs(dmp + my_dmp_idx, NUM_REGS);
        l_samples2do = frame_samples(dmp + my_dmp_idx, &l_rest);
        my_dmp_idx += frame_size;
        steps_done++;
    }

    // if end reached we do nothing but let the audio buffer be rendered to
    // its end, while clocking the sid

    remainder = buf_size - bufpos;
    clock_samples(remainder, buffer + bufpos);

    return steps_done;
}

// call this frequently, to never underrun audio buffer fill
// returns true on end of playback
bool ReSIDDmpPlayer::Update()
{
    D->buf_calculated = false;
    if (D->buf_consumed) {
        // switch buffers
        if (D->buf_ptr_next == D->buf1) {
            D->buf_ptr_next = D->buf2;
            D->buf_ptr_playing = D->buf1;
        } else {
            D->buf_ptr_next = D->buf1;
            D->buf_ptr_playing = D->buf2;
        }
        D->buf_consumed = false;
        D->buf_calculated = true;
        if (FillAudioBuffer()) return false;
    }

    return true;
}

void ReSIDDmpPlayer::SDL_audio_callback(void *userdata, unsigned char *stream,
                                        int len)
{
    D->stat_cnt++;

    if (D->play_state != PLAYER_PLAYING) {
        memset(stream, 0, len);
        return;
    }

    if (D->buf_lock) {
        // FillAuduiBuffer still running
        D->stat_buf_underruns++;
        return;
    }

    // play audio buffer
    memcpy(stream, D->buf_ptr_next, len);

    D->stat_bufwrites++;
    D->buf_consumed = true;

    if (!D->updates_external) {
        if (!Update()) {
            D->play_state = PLAYER_STOPPED;
            memset(stream, 0, len);
        }
    }
}

int ReSIDDmpPlayer::LoadDmp(unsigned char *filename)
{
    return 0;
}
