struct S {
    a: i32,
}

fn get(s: S) -> bool {
    s.a == 1
}

fn main() {
    if get(S { a: 1 }) {
        println!("{}", 1);
    }
}
