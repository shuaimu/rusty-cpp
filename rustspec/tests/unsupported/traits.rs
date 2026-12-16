trait Show {
    fn show(&self) -> i32;
}

struct S {
    a: i32,
}

impl Show for S {
    fn show(&self) -> i32 {
        self.a
    }
}

fn main() {
    let s = S { a: 1 };
    println!("{}", s.show());
}
