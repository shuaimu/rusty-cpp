fn main() {
    println!("{}", later(2));
}

// Functions and structs may be declared after their use.
fn later(x: i32) -> i32 {
    let p = Pt { y: x };
    p.y * 3
}

struct Pt {
    y: i32,
}
