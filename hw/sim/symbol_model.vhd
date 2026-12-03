-- What the symbol generator must draw, for the testbenches: AES-128 written after FIPS 197 apart from the design (its
-- S-box is found from the inverses in GF(2^8), not typed), the random numbers that a key gives, and two tables that
-- turn a number into a symbol.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package symbol_model is

    subtype block_t is std_logic_vector(127 downto 0);
    type number_array is array (0 to 7) of integer range 0 to 65535;

    function encrypt(key : block_t; plain : block_t) return block_t;

    -- Numbers 8 n to 8 n + 7 of a key, one per symbol
    function numbers_of_key(key : block_t; n : integer) return number_array;

    -- A table in which every bit of the number matters, with symbols 0 to 250
    function scrambled_symbol(number : integer) return integer;

    -- The table of an exchange: 16 phases of the vacuum (51 %), then of the signal (19 %) and of the decoy (30 %)
    function exchange_symbol(number : integer) return integer;

end package;

package body symbol_model is

    type int_bytes is array (natural range <>) of integer range 0 to 255;

    function xor_int(a : integer; b : integer) return integer is
    begin
        return to_integer(to_unsigned(a, 8) xor to_unsigned(b, 8));
    end function;

    -- Product in GF(2^8), modulo x^8 + x^4 + x^3 + x + 1
    function multiply(a : integer; b : integer) return integer is
        variable x : integer := a;
        variable y : integer := b;
        variable r : integer := 0;
    begin
        while y > 0 loop
            if y mod 2 = 1 then
                r := xor_int(r, x);
            end if;
            x := 2 * x;
            if x > 255 then
                x := xor_int(x - 256, 16#1B#);
            end if;
            y := y / 2;
        end loop;
        return r;
    end function;

    function make_sbox return int_bytes is
        variable result  : int_bytes(0 to 255);
        variable inverse : integer;
        variable turned  : integer;
    begin
        for a in 0 to 255 loop
            inverse := 0;
            for b in 1 to 255 loop
                if multiply(a, b) = 1 then
                    inverse := b;
                end if;
            end loop;
            result(a) := xor_int(inverse, 16#63#);
            turned    := inverse;
            for i in 1 to 4 loop
                turned    := (2 * turned) mod 256 + turned / 128;
                result(a) := xor_int(result(a), turned);
            end loop;
        end loop;
        return result;
    end function;

    constant SBOX : int_bytes(0 to 255) := make_sbox;

    function encrypt(key : block_t; plain : block_t) return block_t is
        variable w      : int_bytes(0 to 175);   -- the 11 keys of the rounds, one after the other
        variable s, t   : int_bytes(0 to 15);    -- byte 4 c + r is in row r of column c
        variable rcon   : integer := 1;
        variable result : block_t;
    begin
        for i in 0 to 15 loop
            w(i) := to_integer(unsigned(key(127 - 8 * i downto 120 - 8 * i)));
            s(i) := to_integer(unsigned(plain(127 - 8 * i downto 120 - 8 * i)));
        end loop;
        for i in 4 to 43 loop
            for j in 0 to 3 loop
                w(4 * i + j) := w(4 * (i - 1) + j);
            end loop;
            if i mod 4 = 0 then
                for j in 0 to 3 loop
                    w(4 * i + j) := SBOX(w(4 * (i - 1) + (j + 1) mod 4));
                end loop;
                w(4 * i) := xor_int(w(4 * i), rcon);
                rcon     := multiply(rcon, 2);
            end if;
            for j in 0 to 3 loop
                w(4 * i + j) := xor_int(w(4 * i + j), w(4 * (i - 4) + j));
            end loop;
        end loop;

        for i in 0 to 15 loop
            s(i) := xor_int(s(i), w(i));
        end loop;
        for round in 1 to 10 loop
            for c in 0 to 3 loop
                for r in 0 to 3 loop
                    t(4 * c + r) := SBOX(s((4 * (c + r) + r) mod 16));
                end loop;
            end loop;
            for c in 0 to 3 loop
                for r in 0 to 3 loop
                    s(4 * c + r) := t(4 * c + r);
                    if round < 10 then
                        s(4 * c + r) := xor_int(multiply(t(4 * c + r), 2), multiply(t(4 * c + (r + 1) mod 4), 3));
                        s(4 * c + r) := xor_int(s(4 * c + r), t(4 * c + (r + 2) mod 4));
                        s(4 * c + r) := xor_int(s(4 * c + r), t(4 * c + (r + 3) mod 4));
                    end if;
                end loop;
            end loop;
            for i in 0 to 15 loop
                s(i) := xor_int(s(i), w(16 * round + i));
            end loop;
        end loop;

        for i in 0 to 15 loop
            result(127 - 8 * i downto 120 - 8 * i) := std_logic_vector(to_unsigned(s(i), 8));
        end loop;
        return result;
    end function;

    function numbers_of_key(key : block_t; n : integer) return number_array is
        variable drawn  : block_t;
        variable result : number_array;
    begin
        drawn := encrypt(key, std_logic_vector(to_unsigned(n, 128)));
        for j in 0 to 7 loop
            result(j) := to_integer(unsigned(drawn(127 - 16 * j downto 120 - 16 * j))) +
                         256 * to_integer(unsigned(drawn(119 - 16 * j downto 112 - 16 * j)));
        end loop;
        return result;
    end function;

    function scrambled_symbol(number : integer) return integer is
    begin
        return (7 * (number / 256) + number mod 256) mod 251;
    end function;

    function exchange_symbol(number : integer) return integer is
        constant SIGNAL_FROM : integer := 33423;   -- 0.51 * 65536
        constant DECOY_FROM  : integer := 45875;   -- 0.70 * 65536
    begin
        if number < SIGNAL_FROM then
            return 16 * number / SIGNAL_FROM;
        elsif number < DECOY_FROM then
            return 16 + 16 * (number - SIGNAL_FROM) / (DECOY_FROM - SIGNAL_FROM);
        else
            return 32 + 16 * (number - DECOY_FROM) / (65536 - DECOY_FROM);
        end if;
    end function;

end package body;
