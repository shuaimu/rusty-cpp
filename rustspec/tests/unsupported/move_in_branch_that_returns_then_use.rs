struct D {
    id: i32,
}

fn f(c: bool) -> i32 {
    let x = D { id: 1 };
    let v = if c {
        return 0;
        let y = x;
        1
    } else {
        2
    };
    let z = x;
    z.id + v
}

fn main() {
    println!("{}", f(false));
}
