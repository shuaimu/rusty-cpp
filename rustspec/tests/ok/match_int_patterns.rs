fn name(x: i64) -> i32 {
    match x {
        0 => 10,
        -1 => 20,
        9223372036854775807 => 30,
        -9223372036854775808 => 40,
        _ => 50,
    }
}

fn small(x: u8) -> u8 {
    match x {
        255 => return 1,
        0 => 2,
        _ => x / 2,
    }
}

fn main() {
    println!("{}", name(0));
    println!("{}", name(-1));
    println!("{}", name(9223372036854775807));
    println!("{}", name(-9223372036854775807 - 1));
    println!("{}", name(5));
    println!("{}", small(255));
    println!("{}", small(0));
    println!("{}", small(9));
}
