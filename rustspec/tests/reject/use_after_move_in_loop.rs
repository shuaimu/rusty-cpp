struct D {
    id: i32,
}

fn eat(d: D) {}

fn main() {
    let d = D { id: 1 };
    let mut i = 0;
    while i < 2 {
        eat(d);
        i += 1;
    }
}
