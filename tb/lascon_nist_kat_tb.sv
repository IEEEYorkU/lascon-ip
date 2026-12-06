/* =============================================================================
 * Module Name: lascon_nist_kat_tb
 * Description:
 * Official NIST SP 800-232 Known Answer Test (KAT) verification testbench for
 * `lascon_top`. Reads official KAT files directly from
 * `verif/test_vectors/nist_sp800_232/` at simulation time and exercises:
 *   - Ascon-Hash256  (1,025 vectors: Msg len 0..1024 B)
 *   - Ascon-XOF128   (1,025 vectors: Msg len 0..1024 B, 64 B output)
 *   - Ascon-CXOF128  (1,089 vectors: Msg len 0..32 B x Z len 0..32 B, 64 B output)
 *   - Ascon-AEAD128  (1,089 vectors: PT len 0..32 B x AD len 0..32 B, Enc + Dec
 *                     + sampled negative corrupted-tag checks)
 *
 * Stress features:
 *   - Runs vectors back-to-back WITHOUT resetting the DUT between operations.
 *   - Injects randomized input bubbles (s_axis_tvalid) and output backpressure
 *     (m_axis_tready).
 *   - Enforces AXI4-Stream stability assertions on both S_AXIS and M_AXIS.
 *   - Per-vector watchdog timeout to catch FSM deadlocks cleanly.
 *
 * Optional Simulation Plusargs (pass via SIM_ARGS="..."):
 *   +MAX_VECTORS=<N>    : Limit number of vectors run per suite (0 = all)
 *   +ONLY_MODE=<MODE>   : Run only one suite: HASH, XOF, CXOF, or AEAD
 *   +STOP_ON_FAIL=1     : Stop immediately on the first mismatch
 *   (Use make WAVES=1 to dump lascon_nist_kat_tb.vcd)
 * ============================================================================= */

`timescale 1ns / 1ps

module lascon_nist_kat_tb #(
    parameter int LASCON_VARIANT = 0
);
    import lascon_pkg::*;

    // =========================================================================
    // DUT Signals
    // =========================================================================
    logic           clk;
    logic           rst;

    lascon_mode_t   mode_i;
    logic [31:0]    xof_len_i;
    logic           start_i;
    logic           abort_i;
    logic           busy_o;
    logic           done_o;
    logic           tag_fail_o;

    logic [63:0]    s_axis_tdata;
    logic [7:0]     s_axis_tkeep;
    logic [3:0]     s_axis_tuser;
    logic           s_axis_tlast;
    logic           s_axis_tvalid;
    logic           s_axis_tready;

    logic [63:0]    m_axis_tdata;
    logic [7:0]     m_axis_tkeep;
    logic [3:0]     m_axis_tuser;
    logic           m_axis_tlast;
    logic           m_axis_tvalid;
    logic           m_axis_tready;

    lascon_top #(
        .LASCON_VARIANT(LASCON_VARIANT)
    ) dut (.*);

    // =========================================================================
    // Clock & Randomized Downstream Backpressure (M_AXIS)
    // =========================================================================
    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    always_ff @(posedge clk or posedge rst) begin
        if (rst) m_axis_tready <= 1'b0;
        else     m_axis_tready <= ($urandom_range(0, 99) >= 20); // 20% stall
    end

    // =========================================================================
    // Strict AXI4-Stream Protocol Stability Assertions (Verilator & vsim Safe)
    // =========================================================================
    logic        prev_s_valid, prev_m_valid;
    logic        prev_s_ready, prev_m_ready;
    logic [63:0] prev_s_data,  prev_m_data;
    logic [7:0]  prev_s_keep,  prev_m_keep;
    logic [3:0]  prev_s_user,  prev_m_user;
    logic        prev_s_last,  prev_m_last;

    always_ff @(posedge clk) begin
        if (!rst) begin
            if (prev_s_valid && !prev_s_ready) begin
                assert (s_axis_tvalid === 1'b1)        else $fatal(1, "[AXI ERROR] S_AXIS: tvalid dropped while stalled!");
                assert (s_axis_tdata  === prev_s_data) else $fatal(1, "[AXI ERROR] S_AXIS: tdata changed while stalled!");
                assert (s_axis_tkeep  === prev_s_keep) else $fatal(1, "[AXI ERROR] S_AXIS: tkeep changed while stalled!");
                assert (s_axis_tuser  === prev_s_user) else $fatal(1, "[AXI ERROR] S_AXIS: tuser changed while stalled!");
                assert (s_axis_tlast  === prev_s_last) else $fatal(1, "[AXI ERROR] S_AXIS: tlast changed while stalled!");
            end

            if (prev_m_valid && !prev_m_ready) begin
                assert (m_axis_tvalid === 1'b1)        else $fatal(1, "[AXI ERROR] M_AXIS: tvalid dropped while stalled!");
                assert (m_axis_tdata  === prev_m_data) else $fatal(1, "[AXI ERROR] M_AXIS: tdata changed while stalled!");
                assert (m_axis_tkeep  === prev_m_keep) else $fatal(1, "[AXI ERROR] M_AXIS: tkeep changed while stalled!");
                assert (m_axis_tuser  === prev_m_user) else $fatal(1, "[AXI ERROR] M_AXIS: tuser changed while stalled!");
                assert (m_axis_tlast  === prev_m_last) else $fatal(1, "[AXI ERROR] M_AXIS: tlast changed while stalled!");
            end
        end

        prev_s_valid <= s_axis_tvalid; prev_s_ready <= s_axis_tready;
        prev_s_data  <= s_axis_tdata;  prev_s_keep  <= s_axis_tkeep;
        prev_s_user  <= s_axis_tuser;  prev_s_last  <= s_axis_tlast;

        prev_m_valid <= m_axis_tvalid; prev_m_ready <= m_axis_tready;
        prev_m_data  <= m_axis_tdata;  prev_m_keep  <= m_axis_tkeep;
        prev_m_user  <= m_axis_tuser;  prev_m_last  <= m_axis_tlast;
    end

    // =========================================================================
    // Configuration, Counters & Shared Queues
    // =========================================================================
    localparam int WATCHDOG_CYCLES   = 50000;
    localparam int MAX_DETAIL_ERRORS = 5;

    int    cfg_max_vectors  = 0;
    bit    cfg_stop_on_fail = 1'b0;
    string cfg_only_mode    = "";

    int total_pass = 0;
    int total_fail = 0;

    typedef byte byte_q_t[$];

    // TX AXI4-Stream beat queues
    ascon_word_t tx_data[$];
    logic [7:0]  tx_keep[$];
    axi_tuser_t  tx_user[$];
    logic        tx_last[$];

    // RX collected byte queues
    byte         rx_payload[$]; // Digest (Hash/XOF/CXOF), CT (AEAD Enc), or PT (AEAD Dec)
    byte         rx_tag[$];     // 16-byte Tag (AEAD Enc)

    // =========================================================================
    // String & Hex Parsing Helpers
    // =========================================================================
    function automatic string strip_line(input string s);
        int last_idx = s.len() - 1;
        while (last_idx >= 0 && (s.getc(last_idx) == 8'h0A || s.getc(last_idx) == 8'h0D || s.getc(last_idx) == " " || s.getc(last_idx) == "\t")) begin
            last_idx--;
        end
        if (last_idx < 0) return "";
        return s.substr(0, last_idx);
    endfunction

    function automatic bit starts_with(input string s, input string prefix);
        if (s.len() < prefix.len()) return 1'b0;
        return (s.substr(0, prefix.len() - 1) == prefix);
    endfunction

    function automatic logic [3:0] hex_nibble(input byte c);
        if (c >= "0" && c <= "9") return 4'(c - 8'("0"));
        if (c >= "a" && c <= "f") return 4'(c - 8'("a") + 8'd10);
        if (c >= "A" && c <= "F") return 4'(c - 8'("A") + 8'd10);
        $fatal(1, "[KAT PARSE ERROR] Invalid hex character: 0x%02x ('%c')", c, c);
        return 4'h0;
    endfunction

    task automatic parse_hex_bytes(input string hex_str, output byte_q_t out_q);
        string clean = strip_line(hex_str);
        int n = clean.len();
        out_q.delete();
        if (n == 0) return;
        if ((n % 2) != 0) begin
            $fatal(1, "[KAT PARSE ERROR] Odd hex string length (%0d): '%s'", n, clean);
        end
        for (int i = 0; i < n; i += 2) begin
            byte b = {hex_nibble(clean.getc(i)), hex_nibble(clean.getc(i + 1))};
            out_q.push_back(b);
        end
    endtask

    function automatic string bytes_to_hex(input byte_q_t q);
        string res = "";
        for (int i = 0; i < q.size(); i++) begin
            res = {res, $sformatf("%02X", q[i])};
        end
        return res;
    endfunction

    function automatic bit compare_bytes(input byte_q_t actual, input byte_q_t expected);
        if (actual.size() != expected.size()) return 1'b0;
        for (int i = 0; i < actual.size(); i++) begin
            if (actual[i] !== expected[i]) return 1'b0;
        end
        return 1'b1;
    endfunction

    // =========================================================================
    // AXI4-Stream Packing Helpers (Little-Endian Wire Order)
    // =========================================================================
    task automatic clear_tx();
        tx_data.delete();
        tx_keep.delete();
        tx_user.delete();
        tx_last.delete();
    endtask

    task automatic push_beat(
        input ascon_word_t data,
        input logic [7:0]  keep,
        input axi_tuser_t  user,
        input logic        last
    );
        tx_data.push_back(data);
        tx_keep.push_back(keep);
        tx_user.push_back(user);
        tx_last.push_back(last);
    endtask

    // Packs a byte queue into 64-bit little-endian AXI4-Stream beats.
    // Byte 0 -> tdata[7:0], ..., Byte 7 -> tdata[63:56].
    task automatic append_segment_beats(
        input byte_q_t    data_bytes,
        input axi_tuser_t user,
        input bit         emit_empty_beat
    );
        int n = data_bytes.size();
        if (n == 0) begin
            if (emit_empty_beat) begin
                push_beat(64'h0, 8'h00, user, 1'b1);
            end
            return;
        end

        for (int offset = 0; offset < n; offset += 8) begin
            ascon_word_t word = 64'h0;
            logic [7:0]  keep = 8'h00;
            bit          is_last = ((offset + 8) >= n);
            int          chunk = ((n - offset) >= 8) ? 8 : (n - offset);

            for (int b = 0; b < chunk; b++) begin
                word[(8*b) +: 8] = data_bytes[offset + b];
                keep[b]          = 1'b1;
            end
            push_beat(word, keep, user, is_last);
        end
    endtask

    // =========================================================================
    // Core Transaction Execution Engine (No Reset Between Vectors)
    // =========================================================================
    task automatic apply_initial_reset();
        rst           = 1'b1;
        start_i       = 1'b0;
        abort_i       = 1'b0;
        mode_i        = MODE_HASH256;
        xof_len_i     = 32'd0;
        s_axis_tdata  = 64'h0;
        s_axis_tkeep  = 8'h00;
        s_axis_tuser  = TUSER_RESERVED;
        s_axis_tlast  = 1'b0;
        s_axis_tvalid = 1'b0;
        repeat (4) @(posedge clk);
        #1;
        rst = 1'b0;
        repeat (2) @(posedge clk);
        #1;
    endtask

    task automatic run_transaction(
        input  string        tag_label,
        input  lascon_mode_t op_mode,
        input  int           op_xof_len,
        output logic         observed_tag_fail
    );
        bit tx_done = 1'b0;
        bit op_done = 1'b0;
        int cycles  = 0;

        rx_payload.delete();
        rx_tag.delete();
        observed_tag_fail = 1'b0;

        // Ensure DUT is idle before starting next back-to-back operation
        if (busy_o !== 1'b0) begin
            $fatal(1, "[FSM ERROR] %s: DUT busy_o=1 before start_i!", tag_label);
        end

        mode_i    = op_mode;
        xof_len_i = op_xof_len;
        @(posedge clk); #1;
        start_i   = 1'b1;
        @(posedge clk); #1;
        start_i   = 1'b0;

        fork
            // Thread 1: AXI4-Stream Driver with Randomized Input Bubbles
            begin
                for (int i = 0; i < tx_data.size(); i++) begin
                    // Randomly insert 0..2 idle bubble cycles between beats (~20% chance)
                    if ($urandom_range(0, 99) < 20) begin
                        int bubbles = $urandom_range(1, 2);
                        s_axis_tvalid = 1'b0;
                        repeat (bubbles) @(posedge clk);
                        #1;
                    end

                    s_axis_tdata  = tx_data[i];
                    s_axis_tkeep  = tx_keep[i];
                    s_axis_tuser  = tx_user[i];
                    s_axis_tlast  = tx_last[i];
                    s_axis_tvalid = 1'b1;

                    do @(posedge clk); while (!s_axis_tready);
                    #1;
                end
                s_axis_tvalid = 1'b0;
                s_axis_tlast  = 1'b0;
                s_axis_tkeep  = 8'h00;
                s_axis_tuser  = TUSER_RESERVED;
                s_axis_tdata  = 64'h0;
                tx_done = 1'b1;
            end

            // Thread 2: AXI4-Stream Monitor + Completion / Watchdog
            begin
                while (!op_done) begin
                    @(posedge clk);
                    cycles++;

                    if (m_axis_tvalid && m_axis_tready) begin
                        if (m_axis_tuser == TUSER_TAG) begin
                            for (int b = 0; b < 8; b++) begin
                                if (m_axis_tkeep[b]) rx_tag.push_back(m_axis_tdata[(8*b) +: 8]);
                            end
                        end else if (m_axis_tuser == TUSER_CT || m_axis_tuser == TUSER_PT || m_axis_tuser == TUSER_DIGEST) begin
                            for (int b = 0; b < 8; b++) begin
                                if (m_axis_tkeep[b]) rx_payload.push_back(m_axis_tdata[(8*b) +: 8]);
                            end
                        end
                    end

                    if (done_o) begin
                        observed_tag_fail = tag_fail_o;
                        op_done = 1'b1;
                    end else if (cycles >= WATCHDOG_CYCLES) begin
                        $fatal(1, "[TIMEOUT] %s exceeded %0d cycles (tx_done=%0b, busy_o=%0b, rx_payload=%0d B, rx_tag=%0d B)",
                               tag_label, WATCHDOG_CYCLES, tx_done, busy_o, rx_payload.size(), rx_tag.size());
                    end
                end
            end
        join

        // Give 1 cycle after done_o and confirm busy_o returned to 0
        @(posedge clk); #1;
        if (busy_o !== 1'b0) begin
            $fatal(1, "[FSM ERROR] %s: busy_o remained high after done_o!", tag_label);
        end
    endtask

    // =========================================================================
    // Suite 1 & 2: Hash256 and XOF128 KAT Runner
    // =========================================================================
    task automatic run_hash_or_xof_suite(
        input string        suite_name,
        input string        filepath,
        input lascon_mode_t op_mode,
        input int           out_len_bytes
    );
        int      fd;
        string   line, clean;
        int      count_val = -1;
        byte_q_t msg_bytes, exp_md;
        int      suite_pass = 0, suite_fail = 0;
        logic    dummy_tag_fail;

        fd = $fopen(filepath, "r");
        if (fd == 0) $fatal(1, "[ERROR] Could not open KAT file: %s", filepath);

        $display("-------------------------------------------------------------------------");
        $display("[SUITE] %s (%s)", suite_name, filepath);

        while (!$feof(fd)) begin
            if ($fgets(line, fd) == 0) break;
            clean = strip_line(line);

            if (starts_with(clean, "Count = ")) begin
                void'($sscanf(clean, "Count = %d", count_val));
            end else if (clean == "Msg =") begin
                msg_bytes.delete();
            end else if (starts_with(clean, "Msg = ")) begin
                parse_hex_bytes(clean.substr(6, clean.len() - 1), msg_bytes);
            end else if (starts_with(clean, "MD = ")) begin
                parse_hex_bytes(clean.substr(5, clean.len() - 1), exp_md);

                clear_tx();
                append_segment_beats(msg_bytes, TUSER_MSG, 1'b1);
                run_transaction($sformatf("%s Count=%0d", suite_name, count_val), op_mode, out_len_bytes, dummy_tag_fail);

                if (compare_bytes(rx_payload, exp_md) && dummy_tag_fail === 1'b0) begin
                    suite_pass++;
                    total_pass++;
                end else begin
                    suite_fail++;
                    total_fail++;
                    if (suite_fail <= MAX_DETAIL_ERRORS) begin
                        $display("  [FAIL] %s Count=%0d (MsgLen=%0d B)", suite_name, count_val, msg_bytes.size());
                        $display("         EXP (%0d B): %s", exp_md.size(), bytes_to_hex(exp_md));
                        $display("         ACT (%0d B): %s", rx_payload.size(), bytes_to_hex(rx_payload));
                    end
                    if (cfg_stop_on_fail) begin
                        $fclose(fd);
                        $fatal(1, "[STOP_ON_FAIL] Aborting on %s Count=%0d", suite_name, count_val);
                    end
                end

                if (cfg_max_vectors > 0 && (suite_pass + suite_fail) >= cfg_max_vectors) break;
            end
        end

        $fclose(fd);
        $display("[RESULT] %-16s | PASS: %0d | FAIL: %0d", suite_name, suite_pass, suite_fail);
    endtask

    // =========================================================================
    // Suite 3: CXOF128 KAT Runner
    // =========================================================================
    task automatic run_cxof_suite(input string filepath);
        int          fd;
        string       line, clean;
        int          count_val = -1;
        byte_q_t     msg_bytes, z_bytes, exp_md;
        int          suite_pass = 0, suite_fail = 0;
        logic        dummy_tag_fail;
        ascon_word_t z_bitlen;

        fd = $fopen(filepath, "r");
        if (fd == 0) $fatal(1, "[ERROR] Could not open KAT file: %s", filepath);

        $display("-------------------------------------------------------------------------");
        $display("[SUITE] Ascon-CXOF128 (%s)", filepath);

        while (!$feof(fd)) begin
            if ($fgets(line, fd) == 0) break;
            clean = strip_line(line);

            if (starts_with(clean, "Count = ")) begin
                void'($sscanf(clean, "Count = %d", count_val));
            end else if (clean == "Msg =") begin
                msg_bytes.delete();
            end else if (starts_with(clean, "Msg = ")) begin
                parse_hex_bytes(clean.substr(6, clean.len() - 1), msg_bytes);
            end else if (clean == "Z =") begin
                z_bytes.delete();
            end else if (starts_with(clean, "Z = ")) begin
                parse_hex_bytes(clean.substr(4, clean.len() - 1), z_bytes);
            end else if (starts_with(clean, "MD = ")) begin
                parse_hex_bytes(clean.substr(5, clean.len() - 1), exp_md);

                clear_tx();
                // SP 800-232 CXOF: Z0 is 64-bit little-endian encoding of bit-length of Z
                z_bitlen = 64'(z_bytes.size() * 8);
                push_beat(z_bitlen, 8'hFF, TUSER_Z, 1'b0);
                append_segment_beats(z_bytes,   TUSER_Z,   1'b1);
                append_segment_beats(msg_bytes, TUSER_MSG, 1'b1);

                run_transaction($sformatf("CXOF128 Count=%0d", count_val), MODE_CXOF, 64, dummy_tag_fail);

                if (compare_bytes(rx_payload, exp_md) && dummy_tag_fail === 1'b0) begin
                    suite_pass++;
                    total_pass++;
                end else begin
                    suite_fail++;
                    total_fail++;
                    if (suite_fail <= MAX_DETAIL_ERRORS) begin
                        $display("  [FAIL] CXOF128 Count=%0d (ZLen=%0d B, MsgLen=%0d B)",
                                 count_val, z_bytes.size(), msg_bytes.size());
                        $display("         EXP (%0d B): %s", exp_md.size(), bytes_to_hex(exp_md));
                        $display("         ACT (%0d B): %s", rx_payload.size(), bytes_to_hex(rx_payload));
                    end
                    if (cfg_stop_on_fail) begin
                        $fclose(fd);
                        $fatal(1, "[STOP_ON_FAIL] Aborting on CXOF128 Count=%0d", count_val);
                    end
                end

                if (cfg_max_vectors > 0 && (suite_pass + suite_fail) >= cfg_max_vectors) break;
            end
        end

        $fclose(fd);
        $display("[RESULT] %-16s | PASS: %0d | FAIL: %0d", "Ascon-CXOF128", suite_pass, suite_fail);
    endtask

    // =========================================================================
    // Suite 4: AEAD128 KAT Runner (Encryption + Decryption + Negative Tag)
    // =========================================================================
    task automatic run_aead_suite(input string filepath);
        int      fd;
        string   line, clean;
        int      count_val = -1;
        byte_q_t key_bytes, nonce_bytes, pt_bytes, ad_bytes, ct_full_bytes;
        byte_q_t exp_ct, exp_tag, bad_tag;
        int      enc_pass = 0, enc_fail = 0;
        int      dec_pass = 0, dec_fail = 0;
        int      neg_pass = 0, neg_fail = 0;
        logic    obs_tag_fail;

        fd = $fopen(filepath, "r");
        if (fd == 0) $fatal(1, "[ERROR] Could not open KAT file: %s", filepath);

        $display("-------------------------------------------------------------------------");
        $display("[SUITE] Ascon-AEAD128 Enc/Dec (%s)", filepath);

        while (!$feof(fd)) begin
            if ($fgets(line, fd) == 0) break;
            clean = strip_line(line);

            if (starts_with(clean, "Count = ")) begin
                void'($sscanf(clean, "Count = %d", count_val));
            end else if (starts_with(clean, "Key = ")) begin
                parse_hex_bytes(clean.substr(6, clean.len() - 1), key_bytes);
            end else if (starts_with(clean, "Nonce = ")) begin
                parse_hex_bytes(clean.substr(8, clean.len() - 1), nonce_bytes);
            end else if (clean == "PT =") begin
                pt_bytes.delete();
            end else if (starts_with(clean, "PT = ")) begin
                parse_hex_bytes(clean.substr(5, clean.len() - 1), pt_bytes);
            end else if (clean == "AD =") begin
                ad_bytes.delete();
            end else if (starts_with(clean, "AD = ")) begin
                parse_hex_bytes(clean.substr(5, clean.len() - 1), ad_bytes);
            end else if (starts_with(clean, "CT = ")) begin
                parse_hex_bytes(clean.substr(5, clean.len() - 1), ct_full_bytes);

                // Split CT = Ciphertext || 16-byte Tag
                exp_ct.delete();
                exp_tag.delete();
                if (ct_full_bytes.size() < 16) begin
                    $fatal(1, "[KAT PARSE ERROR] AEAD Count=%0d CT shorter than 16 bytes", count_val);
                end
                for (int i = 0; i < ct_full_bytes.size() - 16; i++) begin
                    exp_ct.push_back(ct_full_bytes[i]);
                end
                for (int i = ct_full_bytes.size() - 16; i < ct_full_bytes.size(); i++) begin
                    exp_tag.push_back(ct_full_bytes[i]);
                end

                // --- 4a. AEAD Encryption ---
                clear_tx();
                append_segment_beats(key_bytes,   TUSER_KEY,   1'b0);
                append_segment_beats(nonce_bytes, TUSER_NONCE, 1'b0);
                append_segment_beats(ad_bytes,    TUSER_AD,    1'b0); // Skip AD beats if 0 bytes
                append_segment_beats(pt_bytes,    TUSER_PT,    1'b1); // Emit empty beat if 0 bytes

                run_transaction($sformatf("AEAD-ENC Count=%0d", count_val), MODE_AEAD_ENC, 0, obs_tag_fail);

                if (compare_bytes(rx_payload, exp_ct) && compare_bytes(rx_tag, exp_tag) && obs_tag_fail === 1'b0) begin
                    enc_pass++;
                    total_pass++;
                end else begin
                    enc_fail++;
                    total_fail++;
                    if (enc_fail <= MAX_DETAIL_ERRORS) begin
                        $display("  [FAIL] AEAD-ENC Count=%0d (AD=%0d B, PT=%0d B, tag_fail=%0b)",
                                 count_val, ad_bytes.size(), pt_bytes.size(), obs_tag_fail);
                        $display("         EXP CT  (%0d B): %s", exp_ct.size(), bytes_to_hex(exp_ct));
                        $display("         ACT CT  (%0d B): %s", rx_payload.size(), bytes_to_hex(rx_payload));
                        $display("         EXP TAG (%0d B): %s", exp_tag.size(), bytes_to_hex(exp_tag));
                        $display("         ACT TAG (%0d B): %s", rx_tag.size(), bytes_to_hex(rx_tag));
                    end
                    if (cfg_stop_on_fail) begin
                        $fclose(fd);
                        $fatal(1, "[STOP_ON_FAIL] Aborting on AEAD-ENC Count=%0d", count_val);
                    end
                end

                // --- 4b. AEAD Decryption (Valid Tag) ---
                clear_tx();
                append_segment_beats(key_bytes,   TUSER_KEY,   1'b0);
                append_segment_beats(nonce_bytes, TUSER_NONCE, 1'b0);
                append_segment_beats(ad_bytes,    TUSER_AD,    1'b0);
                append_segment_beats(exp_ct,      TUSER_CT,    1'b1);
                append_segment_beats(exp_tag,     TUSER_TAG,   1'b0);

                run_transaction($sformatf("AEAD-DEC Count=%0d", count_val), MODE_AEAD_DEC, 0, obs_tag_fail);

                if (compare_bytes(rx_payload, pt_bytes) && obs_tag_fail === 1'b0) begin
                    dec_pass++;
                    total_pass++;
                end else begin
                    dec_fail++;
                    total_fail++;
                    if (dec_fail <= MAX_DETAIL_ERRORS) begin
                        $display("  [FAIL] AEAD-DEC Count=%0d (AD=%0d B, CT=%0d B, tag_fail=%0b)",
                                 count_val, ad_bytes.size(), exp_ct.size(), obs_tag_fail);
                        $display("         EXP PT  (%0d B): %s", pt_bytes.size(), bytes_to_hex(pt_bytes));
                        $display("         ACT PT  (%0d B): %s", rx_payload.size(), bytes_to_hex(rx_payload));
                    end
                    if (cfg_stop_on_fail) begin
                        $fclose(fd);
                        $fatal(1, "[STOP_ON_FAIL] Aborting on AEAD-DEC Count=%0d", count_val);
                    end
                end

                // --- 4c. Sampled Negative Decryption (Corrupted Tag every 32nd vector) ---
                if ((count_val % 32) == 1) begin
                    bad_tag = exp_tag;
                    bad_tag[0] = bad_tag[0] ^ 8'h01;

                    clear_tx();
                    append_segment_beats(key_bytes,   TUSER_KEY,   1'b0);
                    append_segment_beats(nonce_bytes, TUSER_NONCE, 1'b0);
                    append_segment_beats(ad_bytes,    TUSER_AD,    1'b0);
                    append_segment_beats(exp_ct,      TUSER_CT,    1'b1);
                    append_segment_beats(bad_tag,     TUSER_TAG,   1'b0);

                    run_transaction($sformatf("AEAD-NEG Count=%0d", count_val), MODE_AEAD_DEC, 0, obs_tag_fail);

                    if (obs_tag_fail === 1'b1) begin
                        neg_pass++;
                        total_pass++;
                    end else begin
                        neg_fail++;
                        total_fail++;
                        if (neg_fail <= MAX_DETAIL_ERRORS) begin
                            $display("  [FAIL] AEAD-NEG Count=%0d: Expected tag_fail_o=1 on corrupted tag, got 0!", count_val);
                        end
                        if (cfg_stop_on_fail) begin
                            $fclose(fd);
                            $fatal(1, "[STOP_ON_FAIL] Aborting on AEAD-NEG Count=%0d", count_val);
                        end
                    end
                end

                if (cfg_max_vectors > 0 && (enc_pass + enc_fail) >= cfg_max_vectors) break;
            end
        end

        $fclose(fd);
        $display("[RESULT] %-16s | PASS: %0d | FAIL: %0d", "AEAD128-ENC", enc_pass, enc_fail);
        $display("[RESULT] %-16s | PASS: %0d | FAIL: %0d", "AEAD128-DEC", dec_pass, dec_fail);
        $display("[RESULT] %-16s | PASS: %0d | FAIL: %0d", "AEAD128-NEG", neg_pass, neg_fail);
    endtask

    // =========================================================================
    // Main Test Entry Point
    // =========================================================================
    initial begin
        void'($value$plusargs("MAX_VECTORS=%d",  cfg_max_vectors));
        void'($value$plusargs("ONLY_MODE=%s",    cfg_only_mode));
        void'($value$plusargs("STOP_ON_FAIL=%d", cfg_stop_on_fail));

        $display("=========================================================================");
        $display("   LASCON NIST SP 800-232 OFFICIAL KAT VERIFICATION SUITE");
        $display("=========================================================================");

        apply_initial_reset();

        if (cfg_only_mode == "" || cfg_only_mode == "HASH") begin
            run_hash_or_xof_suite("Ascon-Hash256",
                "verif/test_vectors/nist_sp800_232/LWC_HASH_KAT_128_256.txt",
                MODE_HASH256, 32);
        end

        if (cfg_only_mode == "" || cfg_only_mode == "XOF") begin
            run_hash_or_xof_suite("Ascon-XOF128",
                "verif/test_vectors/nist_sp800_232/LWC_XOF_KAT_128_512.txt",
                MODE_XOF, 64);
        end

        if (cfg_only_mode == "" || cfg_only_mode == "CXOF") begin
            run_cxof_suite("verif/test_vectors/nist_sp800_232/LWC_CXOF_KAT_128_512.txt");
        end

        if (cfg_only_mode == "" || cfg_only_mode == "AEAD") begin
            run_aead_suite("verif/test_vectors/nist_sp800_232/LWC_AEAD_KAT_128_128.txt");
        end

        $display("=========================================================================");
        $display("   GRAND TOTAL | PASS: %0d | FAIL: %0d", total_pass, total_fail);
        $display("=========================================================================");

        if (total_fail > 0) begin
            $fatal(1, "NIST SP 800-232 KAT suite FAILED with %0d mismatches.", total_fail);
        end else begin
            $display("   ALL OFFICIAL NIST SP 800-232 KAT VECTORS PASSED!");
            $finish;
        end
    end

endmodule
