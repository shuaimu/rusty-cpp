struct S {
    a: i32,
}

impl Drop for S {
    fn drop(&mut self) {
        let t = self;
        println!("{}", t.a);
    }
}

fn main() {
    let s = S { a: 1 };
}
